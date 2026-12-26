require "db"
require "./ql"
require "./host_pattern"
require "./store"

module Gori
  # The Scope lens (DESIGN.md §3): an include/exclude rule set that decides which
  # flows are "interesting". It's primarily a DISPLAY filter — everything is captured,
  # but History/Sitemap show only in-scope flows when active — and it ALSO gates
  # intercept holding. Owned by the TUI (Runner), persisted per project.
  #
  # Each rule has a KIND (include/exclude) and a MATCH_TYPE:
  #   host   — match the host: exact, subdomain (`acme.test` ⊇ `api.acme.test`), or
  #            a `*` glob (`*.acme.test`). Case-insensitive.
  #   string — case-insensitive substring of the full URL `scheme://host/target`.
  #   regex  — regex over the full URL `scheme://host/target`. Case-SENSITIVE (use an
  #            inline `(?i)` flag to opt out) so it matches the SQL `REGEXP` exactly.
  #
  # Evaluation (Burp-style): in scope ⇔ (NO include rules OR a rule matches an include)
  # AND (no exclude rule matches). So excludes-only ⇒ everything except the excludes.
  class Scope
    SETTING_ENABLED = "scope_enabled"
    # Sandbox: a HARD containment gate (distinct from the display lens above). When on,
    # the capture proxy forwards ONLY requests the scope allows and BLOCKS everything
    # else — so a test can only ever touch the range the operator explicitly permitted.
    SETTING_SANDBOX = "scope_sandbox"
    # Bypass hosts: a JSON array of exact hosts and `*.domain` patterns whose CONNECT tunnels
    # are relayed blind — never decrypted, never recorded, never gated by the sandbox. For the
    # traffic a host app's own tools must keep (an AI agent's model API), not for targets.
    SETTING_BYPASS = "scope_bypass_hosts"
    BYPASS_MAX     = 64

    KINDS = ["include", "exclude"]
    TYPES = ["host", "string", "regex"]

    # One scope rule. Immutable: rebuilt on every load/mutate (never edited in place),
    # so the compiled regex is built ONCE here and the proxy hot path never recompiles.
    class Rule
      getter id : Int64
      getter kind : String       # "include" | "exclude"
      getter match_type : String # "host" | "string" | "regex"
      getter pattern : String
      @regex : Regex?
      @pattern_down : String
      # Host rules only (nil for string/regex): the shared host-pattern dialect, compiled
      # once here — see Gori::HostPattern, which the TLS passthrough list uses too.
      @host_pattern : HostPattern::Compiled?
      # The {host, port} a url-level rule can only ever match on, when its pattern spells one
      # out (`Rule.pin_of`); nil when it does not, or for a host rule.
      getter pin : {String, Int32?}?
      # A `string` rule that starts with `scheme://`: the Sandbox reads it as a PREFIX of the URL
      # (`gate_admits?`), not as a substring that may sit in another host's query.
      @origin_string : Bool
      # What the Sandbox gates compare (`gate_admits?`, `gate_excludes?`): the pattern with an
      # explicit DEFAULT port taken out of its origin (`Rule.without_default_port`), because the
      # URL a gate judges never spells one (`Url.gate_url`, `ScopeUrl`) — so `http://h:80/` and
      # `^https://h:443/` were rules nothing could match. The pin keeps the port, so the rule
      # still admits that port only.
      @gate_pattern_down : String
      @gate_regex : Regex?
      # An EXCLUDE regex as the gates run it: case-insensitive, the way a `string` exclude has
      # always compared (`url_down`). A carve-out must hold against `/APP/PRIVATE` on an origin
      # that folds case; on one that does not, blocking a differently-cased path is the safe miss.
      @exclude_regex : Regex?

      def initialize(@id : Int64, @kind : String, @match_type : String, @pattern : String)
        @pin = Rule.pin_of(@match_type, @pattern)
        @origin_string = @match_type == "string" && !Rule.string_pin_authority(@pattern).nil?
        # The pattern is immutable (a Rule is rebuilt, never edited in place), so its
        # lowercased form — compared on every host/string match, once per rule per row
        # of a Scope-filtered reload and per host of a Sitemap reload — is computed ONCE
        # here rather than re-allocated on each `matches?` call (mirrors @regex).
        @pattern_down = @pattern.downcase
        # Precompute the host forms (lowercased + bracket-free, so an IPv6 rule matches
        # whether the flow host was captured bracketed or bare) only for host rules — a
        # string/regex rule never consults them.
        @host_pattern = HostPattern::Compiled.new(@pattern) if @match_type == "host"
        # Compile the regex once. An invalid pattern degrades to nil → never-match,
        # rather than unwinding through SQLite's C REGEXP callback or a proxy fiber.
        # Persisted patterns are validated on add/update; this is defense-in-depth.
        @regex = if @match_type == "regex"
                   begin
                     Regex.new(@pattern)
                   rescue
                     nil
                   end
                 end
        gate_pattern = Rule.without_default_port(@match_type, @pattern)
        @gate_pattern_down = gate_pattern.try(&.downcase) || @pattern_down
        if @match_type == "regex"
          @gate_regex = gate_pattern.try { |g| Regex.new(g) rescue nil } || @regex
          @exclude_regex = (Regex.new(gate_pattern || @pattern, Regex::Options::IGNORE_CASE) rescue nil) if exclude?
        end
      end

      # `pattern` with the scheme's default port removed from the origin it spells, or nil when
      # it spells none or another port: `http://h:80/x` → `http://h/x`, `^https?://h:443/` →
      # `^https?://h/` (443 is a default for one of the schemes the regex allows; the pin, which
      # keeps 443, still holds it to that port).
      def self.without_default_port(match_type : String, pattern : String) : String?
        case match_type
        when "string"
          at = pattern.index("://") || return nil
          return nil unless pattern[0, at].matches?(/\A[A-Za-z][A-Za-z0-9+.-]*\z/)
          stop = pattern.index(/[\/?#]/, at + 3) || pattern.size
          authority = pattern[(at + 3)...stop]
          m = authority.match(/:(\d{1,5})\z/) || return nil
          return nil unless m[1].to_i == Url.default_port(pattern[0, at].to_slice)
          pattern[0, stop - m[0].size] + pattern[stop..]
        when "regex"
          m = pattern.match(REGEX_PIN) || return nil
          port = m[2]?.try(&.to_i) || return nil
          scheme = pattern[1...pattern.index!("://")]
          schemes = scheme.ends_with?("s?") ? [scheme.rchop("?").rchop("s"), scheme.rchop("?")] : [scheme]
          return nil unless schemes.any? { |sch| Url.default_port(sch.to_slice) == port }
          pattern[0, m.begin(2) - 1] + pattern[m.end(2)..]
        end
      end

      # The origin a string or regex rule is tied to, read off its own text: a `string` rule that
      # spells `scheme://host[:port]/…` (a substring of the URL that contains the `://` can only
      # match there), or a `regex` anchored as `^scheme://host[:port]` with the host written out
      # (`\.` for its dots). The port is nil when the pattern names none — such a rule matches
      # the port-free spelling of every port (`Interceptor#gate_spellings`). nil for anything
      # gori cannot read that way, which the pre-handshake gates then treat as "might match any
      # host" (`Scope#connect_verdict`).
      def self.pin_of(match_type : String, pattern : String) : {String, Int32?}?
        authority =
          case match_type
          when "string" then string_pin_authority(pattern)
          when "regex"  then regex_pin_authority(pattern)
          end
        return nil if authority.nil? || authority.empty? || authority.includes?('@') || authority.includes?('*')
        split_pin(authority)
      end

      # The authority a `scheme://host…` string spells. The scheme must be the start of the
      # pattern: `x://h` inside a longer string could sit in another host's path or query.
      protected def self.string_pin_authority(pattern : String) : String?
        at = pattern.index("://") || return nil
        return nil unless pattern[0, at].matches?(/\A[A-Za-z][A-Za-z0-9+.-]*\z/)
        pattern[(at + 3)..].split(/[\/?#]/, 2).first
      end

      # What may follow the host (and port) for the regex to be tied to that host: a path slash
      # (`/`, `\/`), `$`, the end of the pattern, or a group that opens on one of those
      # (`(/|$)`, `(?:\/|$)`). Not `?`, `*`, `+`, `{`, `.` or `|`, any of which make the host
      # text something other than one name (`a\.tests?` matches `a.test` too), and not a group
      # opening on anything else (`(\.evil)?`).
      REGEX_PIN = /\A\^(?:https\?|https|http|wss\?|wss|ws):\/\/((?:[A-Za-z0-9-]|\\\.)+)(?::(\d{1,5}))?(?:\/|\\\/|\$|\z|\((?:\?:)?(?:\/|\\\/|\$))/

      # The authority of a regex anchored as `^scheme://host[:port]` with the host written out.
      private def self.regex_pin_authority(pattern : String) : String?
        m = pattern.match(REGEX_PIN) || return nil
        host = m[1].gsub("\\.", ".")
        (port = m[2]?) ? "#{host}:#{port}" : host
      end

      private def self.split_pin(authority : String) : {String, Int32?}?
        host, _, port_text = authority.rpartition(':')
        host, port_text = authority, "" if host.empty? || authority.starts_with?('[')
        port = port_text.empty? ? nil : port_text.to_i?
        return nil if host.empty? || (!port_text.empty? && (port.nil? || port > 65_535))
        {HostPattern.normalize(host), port}
      end

      def include? : Bool
        @kind == "include"
      end

      # Does this INCLUDE admit a request in the Sandbox? `matches?`, narrowed to what the rule
      # names: an origin string (`https://shop.test/api/`) must be a PREFIX of the URL, and a rule
      # tied to an origin (`pin`) admits that host — and that port, when it names one — only.
      # Without both, `https://shop.test/api/` admitted `http://evil.test/?u=https://shop.test/api/`
      # (the substring sits in the query) on plain HTTP, the one transport whose CONNECT gate
      # (`Scope#connect_verdict`) never ran. `bare` is the dialled host, `HostPattern.normalize`d.
      # The History lens keeps `matches?`: it describes captured rows, this decides what leaves.
      #
      # A regex reads the URL the gate hands it, whose scheme and host `Scope` has already
      # folded (`ScopeUrl::Judged#authority`); its path keeps its case, so a regex stays
      # case-sensitive there by design.
      def gate_admits?(url : String, host : String, url_down : String, bare : String, port : Int32?) : Bool
        ok = case @match_type
             when "string"
               @origin_string ? url_down.starts_with?(@gate_pattern_down) : url_down.includes?(@pattern_down)
             when "regex" then regex_matches?(@gate_regex, url)
             else              matches?(url, host, url_down, bare)
             end
        return false unless ok
        if pin = @pin
          return false unless pin[0] == bare && (pin[1].nil? || pin[1] == port)
        end
        true
      end

      def exclude? : Bool
        @kind == "exclude"
      end

      # Does this EXCLUDE carve `url` out, as the Sandbox and the active-send gates judge it?
      # `matches?`, with a default port in the rule's origin not standing in the way and a
      # regex compared case-insensitively (`@exclude_regex`), like a string exclude.
      def gate_excludes?(url : String, host : String, url_down : String, bare : String?) : Bool
        case @match_type
        when "string" then url_down.includes?(@gate_pattern_down) || url_down.includes?(@pattern_down)
        when "regex"  then regex_matches?(@exclude_regex, url)
        else               matches?(url, host, url_down, bare)
        end
      end

      # `regex` against `url`, scrubbed; an exclude that cannot finish counts as matching and an
      # include that cannot does not (see `matches?`).
      private def regex_matches?(regex : Regex?, url : String) : Bool
        return false unless regex
        regex.matches?(url.scrub)
      rescue
        exclude?
      end

      def host_type? : Bool
        @match_type == "host"
      end

      # Match this rule against a flow. `url` is `scheme://host/target`; `host` is the
      # bare host. Mirrors the SQL `filter` branch-for-branch so the live lens and the
      # History/Sitemap SQL view never disagree.
      def matches?(url : String, host : String) : Bool
        matches?(url, host, url.downcase)
      end

      # Same match, but the caller supplies the already-lowercased url. A `string` rule
      # compares against `url.downcase`, and a Scope evaluator runs EVERY rule against the
      # SAME url — so the 2-arg form re-lowercased the whole url once per string rule (53
      # copies for a 53-exclude scope, on every proxied request). The evaluators lower it
      # ONCE and pass it here; `url_down` is IGNORED for host/regex rules, so the result is
      # byte-identical to the 2-arg form. `url` (unlowered) is kept for the regex subject,
      # which scrubs but must not case-fold.
      def matches?(url : String, host : String, url_down : String) : Bool
        matches?(url, host, url_down, nil)
      end

      # Same match again, but the caller ALSO supplies the host already reduced to the form
      # `HostPattern::Compiled#matches_bare?` compares against (`HostPattern.normalize`).
      # `host_match?` did that reduction itself — a lowercased copy plus a bracket/root-dot
      # peel — once per HOST RULE, and a Scope evaluation runs every include and every
      # exclude against the SAME host, so a scope with a handful of host rules re-normalized
      # it that many times on every proxied request and every CONNECT. The evaluators
      # normalize once and pass it here; nil keeps the 3-arg form (and the specs that call
      # it) normalizing per rule, which is the same string either way.
      def matches?(url : String, host : String, url_down : String, host_bare : String?) : Bool
        case @match_type
        when "host"
          host_bare ? host_match_bare?(host_bare) : host_match?(host)
        when "string"
          url_down.includes?(@pattern_down)
        when "regex"
          r = @regex
          return false unless r
          begin
            # `.scrub` the SUBJECT, not just rescue it. PCRE2 raises `ArgumentError` on a
            # non-UTF-8 subject, and `request_target` does not scrub what came off the wire,
            # so a request whose target carries a raw byte >= 0x80 used to take the rescue
            # below — reporting "no match". On an EXCLUDE rule "no match" means NOT excluded,
            # i.e. the gate fails OPEN, and a peer can dodge a regex exclude by planting one
            # invalid byte in the target. Scrubbing evaluates the rule as written instead.
            # The rescue stays as defense-in-depth for anything else PCRE2 refuses, and fails
            # CLOSED the same way: a subject long enough to exhaust the JIT stack (a target
            # padded to tens of KB) must not slip past an exclude, so an exclude that cannot
            # finish counts as matching, and an include that cannot finish does not.
            r.matches?(url.scrub)
          rescue
            exclude?
          end
        else
          false
        end
      end

      # Exact / subdomain / glob host matching, in the dialect shared with the TLS
      # passthrough list (Gori::HostPattern). Only reachable for a host rule, so
      # @host_pattern is non-nil; `try` keeps a hand-constructed odd rule non-matching
      # rather than raising onto the proxy hot path.
      private def host_match?(host : String) : Bool
        !!@host_pattern.try(&.matches?(host))
      end

      # The same test against an ALREADY-normalized host (see the 4-arg `matches?`).
      private def host_match_bare?(host_bare : String) : Bool
        !!@host_pattern.try(&.matches_bare?(host_bare))
      end
    end

    getter rules : Array(Rule)
    getter store : Store
    getter? enabled : Bool
    # The sandbox flag. Read on the PROXY hot path (sandbox_blocks?/sandbox_blocks_host?)
    # under @mutex while the TUI toggles it; the bare `sandbox?` getter is read only on
    # the TUI render fiber (the sole writer), matching `enabled?`'s discipline.
    getter? sandbox : Bool

    # The include/exclude partition of @rules, precomputed once per rule-list swap. Every
    # per-request evaluator below split @rules with `@rules.select(&.include?)` — a fresh
    # Array minted on EVERY proxied request (and CONNECT). The rules are immutable and only
    # ever REPLACED (never edited in place, see the ctor note), so the partition is derived
    # here alongside the pointer swap instead, exactly as each Rule precomputes its own
    # regex/lowercased pattern. Swapped together with @rules under @mutex, so a matcher reads
    # a consistent {rules, includes, excludes} triple. `assign_rules` is the one writer.
    @includes : Array(Rule)
    @excludes : Array(Rule)
    # Does ANY rule read `url_down`? Only a `string` rule does — `host` and `regex` ignore the
    # argument entirely — so when no rule is one, `url.downcase` is a whole-URL copy minted per
    # request for a value nothing reads. A host-only scope is the ordinary shape of an
    # engagement, so that was the common case paying it. Derived in `assign_rules` beside the
    # partition and read under the SAME @mutex, so the flag can never describe a rule list
    # other than the one being walked.
    @string_rules : Bool
    # Is any EXCLUDE a `string` or `regex` rule? Only those read the url's HOST spelling, so
    # only they need the host-folded second url (`exclude_match_unlocked`); a scope whose
    # excludes are all host rules never builds it. Swapped with @excludes in `assign_rules`.
    @url_excludes : Bool

    @bypass = [] of String
    @generation = 0_i64

    def initialize(@store : Store, @rules : Array(Rule), @enabled : Bool, @sandbox : Bool = false)
      @includes = @rules.select(&.include?)
      @excludes = @rules.select(&.exclude?)
      @string_rules = @rules.any? { |r| r.match_type == "string" }
      @url_excludes = @excludes.any? { |r| !r.host_type? }
      # @rules/@enabled are read on the PROXY hot path (in_scope_url?/may_match_host?/
      # filter/active?) while the TUI fiber mutates them (add/remove/update/toggle).
      # Guard every cross-fiber access with a mutex — only the TUI mutates, so its own
      # render reads are race-free, but proxy reads vs TUI writes need the lock.
      #
      # Guards those fields ONLY, and every critical section it has is a field read or a
      # pointer swap. The store round-trips that used to sit inside it do not: `exec_task` parks
      # the calling fiber on its reply channel until the writer fiber has run the op, and with
      # `busy_timeout=5000` a PEER process holding the write lock can put that reply five seconds
      # away. Two stalls in that wait, and only one of them is this mutex's: SQLite's busy handler
      # sleeps inside C on whichever fiber runs the statement and the scheduler is single-threaded
      # (no -Dpreview_mt), so that part stalls the WHOLE process whatever this mutex does. The
      # part the mutex added is the queue wait — the writer's backlog ahead of our op plus the
      # reply hop, which is ordinary running time — and `sandbox_blocks?` /
      # `sandbox_blocks_host?` / `in_scope_url?` / `may_match_host?` take this same mutex on
      # every proxied request, so holding it across a write serialized every dial, intercept
      # gate and sandbox decision in the process behind that write — and `reload`, which the
      # TUI's data_version poll and headless capture's reload fiber call on a timer, did three
      # store reads inside it. `HostOverrides` measured and fixed exactly this; `Scope` is the
      # sibling that had the same shape.
      @mutex = Mutex.new
      # Serialises WRITERS through this instance, so the dedupe-then-write-then-verify
      # sequences below stay atomic against each other now that they no longer hold
      # @mutex for their duration. Same scope as `HostOverrides#@write_mutex`: it covers
      # this object, not the table — MCP and the CLI each load a `Scope` of their own, and
      # are answered the way a peer PROCESS is (the UNIQUE triple plus the post-write
      # verify), which is the case that has to work regardless.
      @write_mutex = Mutex.new
    end

    def self.load(store : Store) : Scope
      rules, enabled, sandbox, bypass, generation = snapshot(store)
      scope = new(store, rules, enabled, sandbox)
      scope.assign_bypass(bypass, generation)
      scope
    end

    SNAPSHOT_KEYS = [SETTING_ENABLED, SETTING_SANDBOX, SETTING_BYPASS, Store::SCOPE_GENERATION_KEY]

    # Rules, lens flag, sandbox flag, bypass list and scope generation (`Store#scope_generation`)
    # from ONE store read (`Store#scope_snapshot`), so the generation a reload reports is the one
    # the rules it installed were written under.
    protected def self.snapshot(store : Store) : {Array(Rule), Bool, Bool, Array(String), Int64}
      rows, settings = store.scope_snapshot(SNAPSHOT_KEYS)
      rules = rows.map { |(id, kind, match_type, pattern)| Rule.new(id, kind, match_type, pattern) }
      {rules, settings[SETTING_ENABLED]? == "1", settings[SETTING_SANDBOX]? == "1", parse_bypass(settings[SETTING_BYPASS]?),
       settings[Store::SCOPE_GENERATION_KEY]?.try(&.to_i64?) || 0_i64}
    end

    # The scope generation this instance last loaded (`Store::SCOPE_GENERATION_KEY`): what a
    # running capture reports as `applied_generation` once its reload has installed it.
    def generation : Int64
      @mutex.synchronize { @generation }
    end

    # The stored bypass list, every entry re-validated: a row a peer or a hand edit wrote that
    # `bypass_pattern_error` refuses is dropped, never widened into something it did not say.
    protected def self.load_bypass(store : Store) : Array(String)
      parse_bypass(store.setting(SETTING_BYPASS))
    end

    protected def self.parse_bypass(raw : String?) : Array(String)
      return [] of String unless raw
      list = JSON.parse(raw).as_a?.try(&.compact_map(&.as_s?)) || return [] of String
      list.select { |p| bypass_pattern_error(p).nil? }.map { |p| normalize_bypass(p) }.uniq!.first(BYPASS_MAX)
    rescue JSON::ParseException
      [] of String
    end

    # The port a bypass entry that names none relays: HTTPS, which is what a model API speaks.
    BYPASS_DEFAULT_PORT = 443

    # Second-level labels a country-code registry sells names under (`co.uk`, `com.au`, `ac.jp`,
    # `gov.br`): `*.co.uk` is every British company, not one provider.
    BYPASS_SHARED_SECOND_LEVEL = %w[ac co com edu go gob gov govt lg ltd me mil ne net nic nom or org plc sch]
    # Hosting suffixes where every tenant owns a subdomain: a `*.` entry under one of them takes
    # everyone's site out of the Sandbox. Exact hosts there are fine.
    BYPASS_SHARED_HOSTING = %w[amazonaws.com cloudfront.net azurewebsites.net azureedge.net cloudapp.net
      appspot.com run.app web.app firebaseapp.com herokuapp.com github.io gitlab.io pages.dev workers.dev
      netlify.app vercel.app fly.dev onrender.com blogspot.com trycloudflare.com ngrok.io ngrok-free.app]

    # Why `pattern` cannot be a bypass entry, or nil. Deliberately narrower than every other host
    # dialect here: an EXACT host, or `*.` and a domain, each with an optional `:port`, and nothing
    # else — no bare-domain-means-subdomains, no mid-pattern glob, no regex, no path — so a loose
    # entry cannot quietly take a target out of capture and out of the sandbox. A `*.` domain needs
    # two labels or more and must not be a shared suffix: a country registry's second level
    # (`*.co.uk`, `*.com.au`) or a hosting suffix whose subdomains are other people's
    # (`BYPASS_SHARED_HOSTING`). This is a guard against the obvious mistakes, not a public-suffix
    # list.
    def self.bypass_pattern_error(pattern : String) : String?
      p = pattern.strip
      return "a bypass host cannot be empty" if p.empty?
      name, port = split_bypass(p)
      if port && !(1..65_535).includes?(port)
        return "#{p.inspect}: a port is 1 to 65535"
      end
      body = name.starts_with?("*.") ? name[2..] : name
      return "#{p.inspect}: only an exact host or *.domain" if body.includes?('*')
      unless body.matches?(/\A[A-Za-z0-9\p{L}](?:[A-Za-z0-9\p{L}-]*[A-Za-z0-9\p{L}])?(?:\.[A-Za-z0-9\p{L}](?:[A-Za-z0-9\p{L}-]*[A-Za-z0-9\p{L}])?)*\.?\z/)
        return "#{p.inspect}: a host name and an optional :port only (no scheme, path or address brackets)"
      end
      name.starts_with?("*.") ? bypass_suffix_error(p, body) : nil
    end

    # Why `*.domain` is too wide a bypass entry (`bypass_pattern_error`), or nil.
    private def self.bypass_suffix_error(entry : String, domain : String) : String?
      labels = HostPattern.normalize(domain).split('.')
      return "#{entry.inspect}: *. needs a domain of two labels or more" if labels.size < 2
      d = labels.join('.')
      if labels.size == 2 && labels[1].size == 2 && labels[0].in?(BYPASS_SHARED_SECOND_LEVEL)
        return "#{entry.inspect}: #{d} is a registry suffix that other people's domains sit under; list exact hosts"
      end
      if BYPASS_SHARED_HOSTING.any? { |h| d == h || d.ends_with?(".#{h}") }
        return "#{entry.inspect}: #{d} is shared hosting whose subdomains are other people's sites; list exact hosts"
      end
      nil
    end

    # `host[:port]` → {host, port or nil}. A trailing `:digits` is the port; anything else after a
    # colon stays in the name, where `bypass_pattern_error` refuses it.
    protected def self.split_bypass(pattern : String) : {String, Int32?}
      if m = pattern.match(/\A(.+):(\d{1,6})\z/)
        return {m[1], m[2].to_i}
      end
      {pattern, nil}
    end

    # The stored form: the host normalized (`HostPattern.normalize`), `:port` kept only when it is
    # not the default 443.
    def self.normalize_bypass(pattern : String) : String
      name, port = split_bypass(pattern.strip)
      host = name.starts_with?("*.") ? "*.#{HostPattern.normalize(name[2..])}" : HostPattern.normalize(name)
      port && port != BYPASS_DEFAULT_PORT ? "#{host}:#{port}" : host
    end

    # The bypass list as stored, normalized.
    def bypass_hosts : Array(String)
      @mutex.synchronize { @bypass.dup }
    end

    # Is `host`:`port` on the bypass list: the host equal to an exact entry, or a subdomain of a
    # `*.` one (not the domain itself), on the entry's port — 443 when it names none. Never for a
    # host an exclude names (a host exclude, or a url-level exclude pinned to this host and port):
    # a bypass is an authorization to relay unread, and it does not override the operator's
    # explicit carve-out. `scope sync` refuses that combination; this holds for a list set
    # before it did.
    def bypass?(host : String, port : Int32) : Bool
      @mutex.synchronize do
        next false if @bypass.empty?
        bare = HostPattern.normalize(host)
        listed = @bypass.any? do |entry|
          name, entry_port = Scope.split_bypass(entry)
          next false unless port == (entry_port || BYPASS_DEFAULT_PORT)
          name.starts_with?("*.") ? bare.ends_with?(name[1..]) : bare == name
        end
        listed && !@excludes.any? { |r| Scope.exclude_names_host?(r, host, bare, port) }
      end
    end

    # Does exclude `rule` name `host`:`port` outright: a host exclude that matches it, or a
    # url-level exclude pinned to it (and to that port, when the pin has one)?
    protected def self.exclude_names_host?(rule : Rule, host : String, bare : String, port : Int32) : Bool
      if rule.host_type?
        rule.matches?("", host, "", bare)
      elsif pin = rule.pin
        pin[0] == bare && (pin[1].nil? || pin[1] == port)
      else
        false
      end
    end

    # Why the bypass list `bypass` (normalized entries) cannot stand beside the rules `rules`, or
    # nil: an exclude that names a host an entry would relay (`exclude_names_host?`), or one under
    # a `*.` entry. `scope sync` refuses such a document whole, naming both.
    def self.bypass_conflict(rules : Array({String, String, String}), bypass : Array(String)) : String?
      excludes = rules.select { |(kind, _, _)| kind == "exclude" }.map { |(k, t, p)| Rule.new(0_i64, k, t, p) }
      bypass.each do |entry|
        name, entry_port = split_bypass(entry)
        port = entry_port || BYPASS_DEFAULT_PORT
        hit = excludes.find do |r|
          if name.starts_with?("*.")
            domain = name[2..]
            probe = "gori-bypass-probe.#{domain}"
            under = ->(h : String) { h == domain || h.ends_with?(".#{domain}") }
            exclude_names_host?(r, probe, probe, port) ||
              (r.host_type? && under.call(HostPattern.bare(r.pattern.downcase))) ||
              (!r.host_type? && (pin = r.pin) && under.call(pin[0]) && (pin[1].nil? || pin[1] == port))
          else
            exclude_names_host?(r, name, name, port)
          end
        end
        if r = hit
          return "bypass_hosts entry #{entry.inspect} would relay what exclude #{r.match_type} #{r.pattern.inspect} " \
                 "carves out; remove one of them"
        end
      end
      nil
    end

    protected def assign_bypass(list : Array(String), generation : Int64 = 0_i64) : Nil
      @mutex.synchronize do
        @bypass = list
        @generation = generation
      end
    end

    protected def self.load_rules(store : Store) : Array(Rule)
      store.scope_rules.map { |(id, kind, match_type, pattern)| Rule.new(id, kind, match_type, pattern) }
    end

    # Rule count (chrome chip / scope_label) — read on the TUI fiber, the only writer.
    def size : Int32
      @rules.size
    end

    # Count of INCLUDE rules — the Sandbox guidance note distinguishes "blocks
    # out-of-scope" (has includes) from "blocks EVERYTHING" (zero includes ⇒ nothing
    # is allowlisted ⇒ the proxy drops all traffic). Read on the TUI fiber, like `size`.
    def include_count : Int32
      @rules.count(&.include?)
    end

    def active? : Bool
      @mutex.synchronize { active_unlocked? }
    end

    # Has any scope rule at all, REGARDLESS of the enabled flag — drives whether the
    # Sitemap shows scope markers (targets are marked even with the `s` lens off). Kept
    # mutex-guarded so it shares the same discipline as the other rule readers.
    def configured? : Bool
      @mutex.synchronize { !@rules.empty? }
    end

    # Host-level scope membership evaluated against the rules REGARDLESS of the enabled
    # flag, so the Sitemap can mark its targets even when the `s` lens is off. False when
    # no rules exist (nothing to mark). Conservative on url-level (string/regex) includes
    # — a host can't be ruled out by a rule whose path we don't know here — same as
    # may_match_host?; host-type scoping (the common case) is precise.
    def host_in_scope?(host : String) : Bool
      @mutex.synchronize { host_in_scope_unlocked?(host) }
    end

    # Lock-free body so synchronized callers reuse it WITHOUT re-entering the
    # non-reentrant mutex (which would deadlock).
    private def active_unlocked? : Bool
      @enabled && !@rules.empty?
    end

    # The shared Burp-style HOST gate (callers hold @mutex): (no host-affecting includes
    # OR one matches) AND no host-level exclude. Empty rules ⇒ false; may_match_host?
    # short-circuits its own inactive case before calling, so it never reaches the guard.
    private def host_in_scope_unlocked?(host : String) : Bool
      return false if @rules.empty?
      bare = HostPattern.normalize(host) # once for the whole walk, not once per host rule
      inc_ok = @includes.empty? ||
               @includes.any? { |r| r.host_type? && r.matches?("", host, "", bare) } ||
               @includes.any? { |r| !r.host_type? }
      excluded = @excludes.any? { |r| r.host_type? && r.matches?("", host, "", bare) }
      inc_ok && !excluded
    end

    # Full include/exclude evaluation against a flow's URL + host. Used by ClientConn's
    # precise per-request hold gate (and mirrors the SQL `filter` for parity). Returns
    # true when inactive (callers gate on `active?`). Burp-style: in scope ⇔ (no
    # includes OR an include matches) AND no exclude matches.
    def in_scope_url?(url : String, host : String) : Bool
      @mutex.synchronize do
        return true unless active_unlocked?
        matches_url_unlocked?(url, host)
      end
    end

    # `in_scope_url?` for a row that is no flow (a JavaScript reference, a page route), so that it
    # shows where a captured one at the same address does. True with the lens off.
    def lens_shows?(scheme : String, host : String, port : Int32, target : String) : Bool
      @mutex.synchronize { !active_unlocked? || row_in_scope_unlocked?(scheme, host, port, target) }
    end

    # The same REGARDLESS of the `s` display lens: the row-by-row twin of `filter(force: true)`,
    # for a listing asked for "in scope" explicitly. False with no rules at all — such a caller
    # refuses an unconfigured scope first.
    def listed_in_scope?(scheme : String, host : String, port : Int32, target : String) : Bool
      @mutex.synchronize { row_in_scope_unlocked?(scheme, host, port, target) }
    end

    # Whether an INCLUDE names this address and no exclude takes it out: what lets a host nothing
    # was captured from into the Sitemap, and the DOM hooks into a page. A gate, so either rule may
    # spell the port, a default one included, and the target never runs into the host (`gate_url`).
    def names?(scheme : String, host : String, port : Int32, target : String) : Bool
      urls = {Url.gate_url(scheme, host, target), Url.gate_url(scheme, host, target, port)}
      bare = HostPattern.normalize(host)
      @mutex.synchronize do
        urls.any? { |u| down = url_down_unlocked(u); @includes.any?(&.gate_admits?(u, host, down, bare, port)) } &&
          urls.all? { |u| exclude_match_unlocked(u, host, url_down_unlocked(u), bare, gate: true).nil? }
      end
    end

    # The SQL lens's own reading of one address (`rule_cond`; callers hold @mutex): an include
    # without the port, an exclude both ways. Not `excluded?`, whose containment reading refuses
    # more than the lens hides.
    private def row_in_scope_unlocked?(scheme : String, host : String, port : Int32, target : String) : Bool
      url = Scope.request_url(scheme, host, target)
      return false unless matches_url_unlocked?(url, host)
      ported = Url.request_url(scheme, host, target, port)
      ported == url ||
        exclude_match_unlocked(ported, host, url_down_unlocked(ported), HostPattern.normalize(host)).nil?
    end

    # Evaluate include/exclude rules against a URL REGARDLESS of the `s` display lens.
    # Used by Probe Active probes. Differs from the Burp display filter in one safety
    # way: at least one INCLUDE rule is required (excludes-only would otherwise mean
    # "probe the whole internet minus a few hosts" — too aggressive for an automatic
    # outbound scanner). False when no includes exist or the URL is excluded.
    def matches_url?(url : String, host : String) : Bool
      @mutex.synchronize { allowlisted_unlocked?(url, host) }
    end

    # True when any EXCLUDE rule matches the url/host — the "always deny" gate an outbound
    # scanner (Discover) applies in every containment mode, INDEPENDENT of includes and the
    # display lens. (matches_url? requires includes; this asks only "is it carved out?".)
    # An exclude is the operator's carve-out, so it wins under every spelling an origin might
    # resolve (`ScopeUrl.judged`): `/app/../admin`, `/%2e%2e/admin`, `/x/..%2Fadmin`, `//admin`,
    # `..;`, a userinfo or an explicit default port cannot walk around it.
    def excluded?(url : String, host : String) : Bool
      return true unless matching_exclude(url, host).nil?
      return false unless judged = ScopeUrl.judged(url)
      judged.all.any? { |u| u != url && !matching_exclude(u, host).nil? }
    end

    # The first EXCLUDE rule that matches, or nil — `excluded?` with the rule a refusal names.
    def matching_exclude(url : String, host : String) : Rule?
      @mutex.synchronize do
        return nil if @excludes.empty?
        # Both reductions happen ONCE for the whole walk — see Rule#matches?(_, _, _, _).
        # They read @string_rules, which is swapped with @excludes, so they sit inside the
        # lock with it rather than ahead of it; the section still has no yield point, and on
        # the single-threaded scheduler (no -Dpreview_mt) nothing else can run inside it.
        url_down = url_down_unlocked(url)
        bare = HostPattern.normalize(host)
        exclude_match_unlocked(url, host, url_down, bare, gate: true)
      end
    end

    # The first EXCLUDE that matches (callers hold @mutex), asked of the url as spelled AND of
    # its canonical spelling (`Scope.canonical_url`).
    #
    # A `host` rule compares `HostPattern.normalize(host)`, but a `string`/`regex` rule reads the
    # url, which carries the authority exactly as the client or operator typed it. So
    # `acme.test./admin` dodged `exclude string acme.test/admin`, and `ACME.test/internal`,
    # `HTTP://acme.test/internal`, `http://acme.test:80/internal` or `http://u@acme.test/internal`
    # dodged `exclude regex ^http://acme\.test/internal`, while a host include still admitted
    # each: the same origin, a carve-out that did not hold. Only the EXCLUDE side is widened, so
    # it only ever refuses more; an include keeps matching the raw spelling, and no include rule
    # changes meaning. The SQL lens (`filter_sql`) is not widened: History still filters the
    # stored spelling, and this is a containment gate.
    #
    # The second url is built only when a url-level exclude exists, no exclude matched as
    # spelled, and the url is not already canonical, which is the ordinary case.
    #
    # `gate: true` is the containment gates' reading (the Sandbox, `excluded?` for the active
    # sends and Discover): `Rule#gate_excludes?`, so a regex exclude compares case-insensitively
    # and a default port in the rule's origin does not stand in the way. `gate: false` is the
    # live display lens (`in_scope_url?` and friends), which must keep agreeing with the SQL
    # History lens row for row.
    private def exclude_match_unlocked(url : String, host : String, url_down : String, bare : String,
                                       gate : Bool = false) : Rule?
      excludes = ->(r : Rule, u : String, d : String) { gate ? r.gate_excludes?(u, host, d, bare) : r.matches?(u, host, d, bare) }
      if rule = @excludes.find { |r| excludes.call(r, url, url_down) }
        return rule
      end
      return nil unless @url_excludes
      return nil unless canonical = Scope.canonical_url(url)
      canonical_down = url_down_unlocked(canonical)
      @excludes.find { |r| !r.host_type? && excludes.call(r, canonical, canonical_down) }
    end

    # `url` in canonical form, or nil when it already is: the scheme lowercased, a userinfo
    # dropped, the host folded the way `HostPattern.normalize` folds it (lowercased, trailing
    # root dots stripped; brackets kept so an IPv6 url still reads as one), and a digits-only
    # port written as plain decimal (`:08080` is `:8080`, the port `URI.parse` dials) and
    # dropped when it is the scheme's default (an empty one too, RFC 3986 §3.2.3). A port that
    # is not digits only stays as written. Path, query and fragment are kept as written.
    # Lexical (`Url.authority_span`), so a port or byte `URI.parse` refuses cannot skip it; an
    # already-canonical url is answered from its bytes, with nothing allocated.
    def self.canonical_url(url : String) : String?
      return nil unless span = Url.authority_span(url)
      bytes = url.to_slice
      scheme = bytes[0, span.scheme_end]
      hs = span.host_start
      he = span.host_end
      port = Scope.canonical_port(bytes, span)
      return nil unless port || span.userinfo? || scheme.any? { |b| 0x41_u8 <= b <= 0x5a_u8 } ||
                        (he > hs && (bytes[he - 1] == '.'.ord ||
                        (hs...he).any? { |i| (0x41_u8 <= bytes[i] <= 0x5a_u8) || bytes[i] >= 0x80_u8 }))
      host = HostPattern.down(String.new(bytes[hs, he - hs])).rstrip('.')
      rest = port ? span.auth_end : he
      canonical = String.build do |io|
        scheme.each { |b| io.write_byte(AsciiBytes.downcase(b)) }
        io << "://" << host
        io << ':' << port unless port.nil? || port.empty?
        io.write(bytes[rest, bytes.size - rest])
      end
      canonical == url ? nil : canonical
    end

    # The port `canonical_url` writes in place of the one `bytes` spells, or nil to keep that one
    # as it is: "" to drop a default (or empty) port, the decimal without its leading zeros for
    # any other digits-only port that had them. Answered on the bytes; a String is built only
    # when the port is rewritten.
    protected def self.canonical_port(bytes : Bytes, span : Url::AuthoritySpan) : String?
      return nil unless start = span.port_start
      return "" if start == span.auth_end
      digits = bytes[start, span.auth_end - start]
      return nil unless Url.digits?(digits)
      zeros = 0
      while zeros < digits.size - 1 && digits[zeros] == '0'.ord
        zeros += 1
      end
      plain = digits[zeros, digits.size - zeros]
      default = Url.default_port(bytes[0, span.scheme_end])
      return "" if default && plain == (default == 80 ? "80" : "443").to_slice
      zeros == 0 ? nil : String.new(plain)
    end

    # The id of the first INCLUDE rule that matches — the audit trail the active-sender gate
    # (`Outbound#evaluate`) stamps on a request it has ALREADY confirmed allowlisted. It used
    # to re-walk the whole rule list (`rules.find { |r| r.include? && r.matches? }`) and
    # re-lower the url once per include; this reuses the precomputed @includes and lowers the
    # url once, like the allowlist evaluators, and reads under @mutex rather than off the bare
    # getter. @includes keeps @rules order, so the first match is the same rule as before.
    def matching_include_id(url : String, host : String) : Int64?
      @mutex.synchronize do
        return nil if @includes.empty?
        url_down = url_down_unlocked(url) # see `excluded?` for why both sit inside the lock
        bare = HostPattern.normalize(host)
        @includes.find { |r| r.matches?(url, host, url_down, bare) }.try(&.id)
      end
    end

    # The ALLOWLIST evaluation (callers hold @mutex): true ⇔ at least one INCLUDE rule
    # matches AND no EXCLUDE matches. Empty includes ⇒ false — "nothing is explicitly
    # allowed". SHARED by the Probe Active gate (matches_url?) and the Sandbox block gate
    # (sandbox_blocks?): both INTENTIONALLY reject a scope with no includes rather than
    # treating it as allow-all (the Burp display filter's rule in matches_url_unlocked?),
    # because an empty or excludes-only scope is not an "allowed range" to probe or let
    # through — it's the whole internet minus a few hosts.
    private def allowlisted_unlocked?(url : String, host : String) : Bool
      return false if @includes.empty?
      url_down = url_down_unlocked(url)
      bare = HostPattern.normalize(host)
      @includes.any? { |r| r.matches?(url, host, url_down, bare) } &&
        exclude_match_unlocked(url, host, url_down, bare).nil?
    end

    # Pure Burp evaluation (includes empty ⇒ match all; then carve excludes). Shared by
    # in_scope_url? when the display lens is on. Rules must already be non-empty (active?
    # requires that); still guards empty for defense-in-depth.
    private def matches_url_unlocked?(url : String, host : String) : Bool
      return false if @rules.empty?
      url_down = url_down_unlocked(url)
      bare = HostPattern.normalize(host)
      inc_ok = @includes.empty? || @includes.any? { |r| r.matches?(url, host, url_down, bare) }
      inc_ok && exclude_match_unlocked(url, host, url_down, bare).nil?
    end

    # Conservative HOST-level check behind `Interceptor#intercepts_host?`, made BEFORE any
    # request exists (so no path/URL is known yet). A host is *potentially* in scope when
    # includes don't rule it out — no includes, OR a host-include matches, OR any url-level
    # include exists (its path we can't know yet) — AND no HOST-level exclude fully covers it
    # (url-level excludes only kill specific paths, never a whole host). The precise per-message
    # call is `in_scope_url?` via `intercepts_request?`/`intercepts_response?`, which do not
    # consult this. It used to drive the Tunnel's h2→h1 downgrade as well; #492 step 3 made the
    # hold work per stream on h2 and removed that.
    def may_match_host?(host : String) : Bool
      @mutex.synchronize { active_unlocked? ? host_in_scope_unlocked?(host) : true }
    end

    # --- Sandbox: the hard containment gate (safe-testing) ---------------------------
    # When ON, the capture proxy forwards ONLY the requests the scope ALLOWS
    # (allowlisted_unlocked?: ≥1 include matches, no exclude) and BLOCKS everything else —
    # including ALL traffic when no include rule exists. INDEPENDENT of the display lens
    # (`enabled?`): a blocking policy, not a view filter. It reuses the ALLOWLIST eval, NOT
    # the Burp display filter, so "no includes" means "block all" (the safe default), never
    # "allow all". Read on the proxy hot path under @mutex; toggled by the TUI.

    # Precise per-REQUEST block decision (ClientConn). `url` is `scheme://host/target` —
    # the SAME value in_scope_url?/the SQL filter build, so a blocked request lines up
    # exactly with the History row it would have been. Returns false when the sandbox is
    # off (nothing is ever blocked). One lock covers both the flag and the rule eval.
    def sandbox_blocks?(url : String, host : String) : Bool
      sandbox_blocks_request?([url], host)
    end

    # The per-request block decision over every spelling of ONE request. `spellings` are the
    # ways the gate may write it (`Interceptor#sandbox_blocks?` adds the port-bearing one for a
    # non-default port, so an include written for `host:8443` admits that port and no other);
    # `port` is the port gori dials (read off the first spelling when nil). Each spelling is also
    # judged as an origin might resolve it (`ScopeUrl.judged`).
    #
    # Blocked when an exclude matches ANY of those spellings. Otherwise allowed only when an
    # include admits (`Rule#gate_admits?`) the request as sent AND as resolved — the folded or
    # the literal resolution, so an include written with `;v=1` or `%7E` keeps matching its own
    # spelling — AND, when the path holds a `#`, as a server that reads `#` as a path character
    # resolves it, AND, when decoding every escape exposes dot segments the plain resolution did
    # not see (`/api/..%2F..%2Fadmin`), as decoded. A legitimate `%2F` inside an included path
    # exposes no dot segment and is judged as before. So a path that only LOOKS in scope
    # (`/api/../admin` under an include for `/api/`) and one that dodges an exclude by spelling
    # are both blocked.
    def sandbox_blocks_request?(spellings : Array(String), host : String, port : Int32? = nil) : Bool
      @mutex.synchronize do
        return false unless @sandbox
        return true if @includes.empty?
        bare = HostPattern.normalize(host)
        port ||= spellings.first?.try { |u| Url.authority_span(u).try { |span| Url.effective_port(u, span) } }
        judged = spellings.map { |u| ScopeUrl.judged(u) || ScopeUrl::Judged.new(u, u, u, nil, nil, nil, nil, false) }
        return true if judged.any? { |j| j.all.any? { |u| exclude_match_unlocked(u, host, url_down_unlocked(u), bare, gate: true) } }
        !include_admits_unlocked?(spellings, judged, host, bare, port)
      end
    end

    # The include half of `sandbox_blocks_request?` (callers hold @mutex): every group of
    # spellings that must be admitted has a member an include admits.
    private def include_admits_unlocked?(spellings : Array(String), judged : Array(ScopeUrl::Judged),
                                         host : String, bare : String, port : Int32?) : Bool
      # As sent, with the authority folded beside it (`ScopeUrl.fold_authority`), so a pinned
      # regex include reads `http://SHOP.test/app` as the `shop.test` it is.
      sent = spellings + spellings.compact_map { |u| ScopeUrl.fold_authority(u) }
      groups = [sent, judged.flat_map { |j| [j.folded, j.literal] }]
      groups << judged.flat_map { |j| [j.folded_kept, j.literal_kept].compact }
      if judged.any?(&.decoded_exposes_dots)
        groups << judged.compact_map(&.decoded)
        groups << judged.compact_map(&.decoded_kept)
      end
      groups.all? do |urls|
        urls.empty? && !urls.same?(sent) ||
          urls.any? { |u| d = url_down_unlocked(u); @includes.any?(&.gate_admits?(u, host, d, bare, port)) }
      end
    end

    # The Sandbox's answer for a connection to `host`:`port` before any request on it exists
    # (a CONNECT, a SOCKS5 CONNECT, a TLS tunnel about to probe its origin):
    #
    #   :admitted   a host rule admits the host, or a url-level include pinned to this host (and
    #               to this port, when the rule names one — `Rule.pin_of`) does. Contacting the
    #               origin is in scope.
    #   :undecided  only a url-level include gori cannot tie to a host might match one of its
    #               paths. The client may open the tunnel, but nothing is dialled until a request
    #               on it passes the per-request gate (no ALPN probe, no blind tunnel, no h2c).
    #   :blocked    nothing could admit any request to it: refuse before answering.
    #
    # The sandbox off is :admitted.
    def connect_verdict(host : String, port : Int32) : Symbol
      @mutex.synchronize do
        next :admitted unless @sandbox
        next :blocked unless host_allowlisted_unlocked?(host)
        next :admitted if admitted_origin_unlocked?(host, port)
        @includes.any? { |r| !r.host_type? && r.pin.nil? } ? :undecided : :blocked
      end
    end

    # A host rule admits `host`, or an include pinned to it (and to `port`, when the pin has one).
    private def admitted_origin_unlocked?(host : String, port : Int32) : Bool
      bare = HostPattern.normalize(host)
      @includes.any? do |r|
        if pin = r.pin
          pin[0] == bare && (pin[1].nil? || pin[1] == port)
        else
          r.host_type? && r.matches?("", host, "", bare)
        end
      end
    end

    # `connect_verdict` is :undecided.
    def sandbox_host_undecided?(host : String, port : Int32) : Bool
      connect_verdict(host, port) == :undecided
    end

    # May a connection to `host`:`port` be relayed BLIND — a TLS-passthrough host, a CONNECT with
    # no MITM — when no gate will ever read a request on it? Always with the sandbox off. With it
    # on, only when a HOST rule admits the host outright and no url-level exclude could carve
    # something out of it (an unpinned one, or one pinned to this host and port): a blind tunnel
    # carries every path, so a rule that admits some paths of a host, or refuses some, cannot
    # vouch for it. `connect_verdict` :admitted alone is not enough — a pinned `https://h/api/`
    # admits contacting `h`, not relaying `/admin` to it unread.
    def blind_relay_allowed?(host : String, port : Int32) : Bool
      @mutex.synchronize do
        next true unless @sandbox
        next false unless host_allowlisted_unlocked?(host)
        bare = HostPattern.normalize(host)
        next false unless @includes.any? { |r| r.host_type? && r.matches?("", host, "", bare) }
        @excludes.none? do |r|
          next false if r.host_type?
          pin = r.pin
          pin.nil? || (pin[0] == bare && (pin[1].nil? || pin[1] == port))
        end
      end
    end

    # Coarse HOST-level block for the pre-handshake gates (CONNECT, transparent SNI, reverse),
    # made BEFORE any request exists (no path/URL yet). Blocks only when the host CAN'T be in
    # scope, so a partially-in-scope host is still tunnelled and then gated PER REQUEST — by
    # `ClientConn#handle_request` on h1 and by `H2::StreamGate` on h2 (#492 step 4). That per-
    # request gate is not optional garnish on this one: a url-level include (whose path we can't
    # know here) keeps EVERY host allowed past this point, so with a path-scoped scope this
    # method blocks nothing and `sandbox_blocks?` does the entire job. Only a host-level include
    # set that excludes the host — or an empty allowlist — blocks it outright here. Returns
    # false when the sandbox is off.
    def sandbox_blocks_host?(host : String) : Bool
      @mutex.synchronize { @sandbox && !host_allowlisted_unlocked?(host) }
    end

    # HOST-level ALLOWLIST membership (callers hold @mutex): the host CAN be in scope when
    # includes aren't empty AND (a host-include matches OR any url-level include exists —
    # its path might match on this host) AND no HOST-level exclude fully covers it. Mirrors
    # host_in_scope_unlocked? but with the allowlist's empty-includes ⇒ false rule.
    private def host_allowlisted_unlocked?(host : String) : Bool
      return false if @includes.empty?
      bare = HostPattern.normalize(host) # once for the whole walk — see host_in_scope_unlocked?
      inc_ok = @includes.any? { |r| r.host_type? && r.matches?("", host, "", bare) } ||
               @includes.any? { |r| !r.host_type? }
      excluded = @excludes.any? { |r| r.host_type? && r.matches?("", host, "", bare) }
      inc_ok && !excluded
    end

    # These three return whether the persisted sandbox flag COMMITTED (false = store
    # busy/locked/closing), exactly as `enable`/`disable` do for the enabled flag beside
    # them. The in-memory `@sandbox` is set either way, and one `Scope` instance is shared
    # by the Interceptor and by every `Outbound` built from it — so a dropped write is not
    # merely "does not survive restart": the next `reload` re-reads the PERSISTED value and
    # silently reverts the gate a surface has already reported as on.
    def toggle_sandbox : Bool
      @write_mutex.synchronize { set_sandbox(!@mutex.synchronize { @sandbox }) }
    end

    def enable_sandbox : Bool
      @write_mutex.synchronize { set_sandbox(true) }
    end

    def disable_sandbox : Bool
      @write_mutex.synchronize { set_sandbox(false) }
    end

    # The `host` column with a SURROUNDING bracket pair peeled — the SQL twin of
    # `HostPattern.bare`, which `Rule#host_match?` applies to the flow host before matching.
    # host_cond peeled the PATTERN only, and this file's comment claimed both; a flow captured
    # as `[::1]` was therefore in scope at every live gate (intercept hold, sandbox, Probe
    # allowlist, the Sitemap marker) while the History/Sitemap SQL lens hid it — and no host
    # rule could reach it, since a `[::1]` pattern is bared to `::1` on the way in too. That
    # host shape is not exotic: `resolve_forward` puts a plain-HTTP forward-proxy request's
    # absolute-form target through `URI#host`, which hands back IPv6 literals BRACKETED, and
    # FlowMapper stores it verbatim.
    #
    # Spelled as the pair test rather than `trim(host, '[]')` so it peels exactly what
    # `HostPattern.bare` peels: a half-bracketed oddity like `[::1` keeps its bracket on both
    # sides of the parity, instead of the two disagreeing again in the other direction.
    #
    # The `rtrim(…, '.')` is the other half of that same peel — `HostPattern.bare` strips every
    # trailing ROOT DOT (see its comment for why `acme.test.` is the same host), and SQLite's
    # `rtrim(X, '.')` removes exactly the run of trailing dots Crystal's `rstrip('.')` does.
    # Outside the bracket CASE, in that order, because that is the order `bare` applies them.
    HOST_BARE = "rtrim((CASE WHEN substr(host, 1, 1) = '[' AND substr(host, -1) = ']' " \
                "THEN substr(host, 2, length(host) - 2) ELSE host END), '.')"

    # A SQL filter selecting in-scope flows (QL::EMPTY when inactive). The URL the
    # string/regex rules see is `scheme || '://' || host || target` — the same value
    # `in_scope_url?` builds in memory. Combined Burp-style:
    #   ( <includes OR'd, or 1 when none>  [AND NOT (<excludes OR'd>)] )
    # `force: true` builds the include/exclude SQL even when the `s` display lens is OFF — the
    # opt-in `gori run history --in-scope` uses it to apply the rules regardless of the persisted
    # flag, exactly as the TUI History lens applies `filter` when the flag is on. Still EMPTY
    # (match-all) when no rules exist, so a caller that wants "nothing when unconfigured" must
    # check `configured?` itself rather than relying on this.
    def filter(force : Bool = false) : QL::Filter
      @mutex.synchronize do
        return QL::EMPTY unless force || active_unlocked?
        Scope.filter_sql(@rules)
      end
    end

    # The include/exclude SQL for a rule set, with no flag and no lock of its own. Split out of
    # `filter` so the same assembly answers a QL `scope:` term (`ql_lens`, which must build it
    # under the mutex it is already holding) — one predicate, one spelling, not a second copy
    # that drifts the way the SQL and in-memory halves did before PR #688.
    def self.filter_sql(rules : Array(Rule)) : QL::Filter
      inc_conds = [] of String
      exc_conds = [] of String
      # Bucket the values with their conditions. The SQL below is assembled
      # includes-then-excludes, but the rules are in rule-id order, so a single flat array
      # bound an exclude's pattern to an include's `?` (and vice versa) whenever an
      # exclude rule was stored first — the filter then silently described a different
      # set than `in_scope_url?`. Same placeholder/value discipline QL.tree_sql documents.
      inc_args = [] of DB::Any
      exc_args = [] of DB::Any
      rules.each do |rule|
        cond, cargs = rule_cond(rule)
        if rule.include?
          inc_conds << cond
          inc_args.concat(cargs)
        else
          exc_conds << cond
          exc_args.concat(cargs)
        end
      end
      inc_sql = inc_conds.empty? ? "1" : "(#{inc_conds.join(" OR ")})"
      exc_sql = exc_conds.empty? ? "" : " AND NOT (#{exc_conds.join(" OR ")})"
      QL::Filter.new("(#{inc_sql}#{exc_sql})", inc_args + exc_args)
    end

    # This project's scope as a QL `scope:in` / `scope:out` term sees it (see `QL::ScopeLens`):
    # the include/exclude predicate REGARDLESS of the persisted `s` flag — same `force: true`
    # reading `gori run history --in-scope` takes, because a filter term is the operator asking
    # a question and not a mode — or the UNCONFIGURED lens when there are no rules, which makes
    # both spellings match nothing rather than one of them matching every flow.
    #
    # Built inline under the ONE lock rather than by calling `configured?` and
    # `filter(force: true)`: @mutex is not reentrant (see `active_unlocked?`), so the obvious
    # spelling of this method deadlocks — and reading the two through separate acquisitions
    # would let a rule land between them and answer about two different rule sets.
    def ql_lens : QL::ScopeLens
      @mutex.synchronize do
        QL::ScopeLens.new(@rules.empty? ? nil : Scope.filter_sql(@rules))
      end
    end

    # `ql_lens` for a caller holding only a STORE — `Colormarker` (whose rules are compiled off
    # a store, not off the TUI's Scope object) and the one-shot CLI/MCP surfaces. Reads the
    # rules where they live, so it cannot serve a snapshot a peer process has already changed.
    def self.ql_lens(store : Store) : QL::ScopeLens
      rules = load_rules(store)
      QL::ScopeLens.new(rules.empty? ? nil : filter_sql(rules))
    end

    # The rule holding the kind/type/pattern triple (`scope_rules` is UNIQUE on it), other than
    # rule `except` — nil when none does. One home for the duplicate question every writing
    # surface asks BEFORE `add`/`update`, whose single `false` cannot tell a deterministic
    # duplicate from a busy store (#414, #1693), and for the read-back of the id `add` assigned.
    def find_rule(kind : String, match_type : String, pattern : String, except : Int64? = nil) : Rule?
      pattern = pattern.strip
      rules_snapshot.find { |r| r.id != except && r.kind == kind && r.match_type == match_type && r.pattern == pattern }
    end

    # Add a rule (validates regex, dedupes on the kind/type/pattern triple). Returns
    # false (no-op) on an empty pattern, an invalid regex, a duplicate — or a store write
    # that did not commit.
    #
    # That last case used to return TRUE: unlike update/remove (exec_task_ok) the INSERT goes
    # through exec_task, which reports nothing, so a busy/locked/closing store rolled the
    # batch back and `add` still said yes. The rule then wasn't in the store OR in @rules, and
    # every caller reported a rule that gates traffic but does not exist — MCP even emitted
    # `{"id": null}` as ordinary success. The reload right above already fetches the truth, so
    # the answer is simply to look: present ⇒ stored.
    def add(kind : String, match_type : String, pattern : String) : Bool
      pattern = pattern.strip
      return false if pattern.empty? || !KINDS.includes?(kind) || !Scope.valid?(match_type, pattern)
      added = @write_mutex.synchronize do
        # `next`, not `return`: the config event below is emitted OUTSIDE the mutex (a store
        # round-trip has no business holding this lock), so the method must reach its own end.
        next false if find_rule(kind, match_type, pattern)
        @store.add_scope_rule(kind, match_type, pattern)
        reload_rules
        !find_rule(kind, match_type, pattern).nil?
      end
      # Only a COMMITTED write is a change. `add` answers by re-reading its own reload precisely
      # because the store cannot tell it otherwise, and an attempt recorded as a change would
      # put a rule in the audit trail that never gated a request.
      ConfigLog.record(@store, "scope_add", "scope rule added — #{kind} #{match_type} #{pattern.inspect}") if added
      added
    end

    # Edit a rule in place (by id). Same validation; dedupes against OTHER rules so a
    # no-op self-edit is allowed. Returns false on empty/invalid/duplicate.
    def update(id : Int64, kind : String, match_type : String, pattern : String) : Bool
      pattern = pattern.strip
      return false if pattern.empty? || !KINDS.includes?(kind) || !Scope.valid?(match_type, pattern)
      changed = @write_mutex.synchronize do
        next false if find_rule(kind, match_type, pattern, except: id)
        # The store's answer, not an unconditional `true`. `update_scope_rule` is `exec_task_ok`
        # and has always reported whether the UPDATE committed; `remove` below returns it, and
        # `HostOverrides#update` next door returns it with the note "false also when the store
        # write rolled back (busy/locked), not just on dup" — this was the one sibling still
        # discarding it. `ProjectView#commit_scope_rule`, its only caller, is written around
        # getting it: it settles the duplicate case itself so that "whatever false survives that
        # is the store", and answers `:failed` — "the store refused the write, the scope is
        # unchanged". That branch was unreachable for an EDIT, so an operator who narrowed a
        # rule was told the scope had changed while the old, wider pattern was still the one
        # gating what may be probed and fuzzed.
        #
        # The dup pre-check above is not the whole guard: it reads THIS object's snapshot, so a
        # rule another instance added since the last reload is invisible to it and the write
        # then violates the table's UNIQUE triple and rolls back. That is the reachable path,
        # and it is the one that used to report success.
        committed = @store.update_scope_rule(id, kind, match_type, pattern)
        reload_rules
        committed
      end
      ConfigLog.record(@store, "scope_update", "scope rule changed — #{kind} #{match_type} #{pattern.inspect}") if changed
      changed
    end

    # Returns whether the DELETE COMMITTED (false = store busy/locked/closing).
    #
    # Unlike `add` above — where `add_scope_rule` goes through `exec_task` and genuinely
    # reports nothing, so looking at the reloaded list is the only answer available —
    # `remove_scope_rule` is `exec_task_ok` and has had the answer all along. Dropping it made
    # every caller claim a security rule was deleted while it was still gating traffic, and
    # each surface invented its own workaround: MCP bypassed `Scope` entirely to reach the
    # flag, and the CLI re-read the reloaded rule list. One dropped return value, three
    # treatments — so it is returned here instead.
    def remove(id : Int64) : Bool
      # Captured BEFORE the delete: the audit line has to name the rule that is going, and after
      # `reload_rules` there is nothing left to name it with.
      doomed = rules_snapshot.find { |r| r.id == id }
      ok = @write_mutex.synchronize do
        removed = @store.remove_scope_rule(id)
        reload_rules
        removed
      end
      if ok && (r = doomed)
        ConfigLog.record(@store, "scope_remove", "scope rule removed — #{r.kind} #{r.match_type} #{r.pattern.inspect}")
      end
      ok
    end

    # What `sync` would change: the rules to add and to remove (as {kind, match_type, pattern}),
    # and the flags that would move ({from, to}, nil when the document leaves one alone or it is
    # already so). `none?` is the idempotent re-run.
    record SyncDiff, add : Array({String, String, String}), remove : Array(Rule),
      enabled : {Bool, Bool}? = nil, sandbox : {Bool, Bool}? = nil,
      bypass : {Array(String), Array(String)}? = nil do
      def none? : Bool
        add.empty? && remove.empty? && enabled.nil? && sandbox.nil? && bypass.nil?
      end
    end

    # The change that would make this scope exactly `rules`, with `enabled`/`sandbox` set when
    # given. Rules are compared by their {kind, match_type, pattern} triple, so a re-run of the
    # same document is no change at all; ids in a document are not read.
    #
    # `rules` nil leaves the rules alone (no add, no remove), the way a nil flag leaves its flag.
    def sync_diff(rules : Array({String, String, String})?, enabled : Bool? = nil, sandbox : Bool? = nil,
                  bypass : Array(String)? = nil) : SyncDiff
      current = rules_snapshot
      wanted = rules.try(&.uniq)
      have = current.map { |r| {r.kind, r.match_type, r.pattern} }.to_set
      add = wanted ? wanted.reject { |w| have.includes?(w) } : [] of {String, String, String}
      remove = wanted ? current.reject { |r| wanted.includes?({r.kind, r.match_type, r.pattern}) } : [] of Rule
      now_enabled, now_sandbox, now_bypass = @mutex.synchronize { {@enabled, @sandbox, @bypass.dup} }
      wanted_bypass = bypass.try(&.map { |p| Scope.normalize_bypass(p) }.uniq!)
      SyncDiff.new(add, remove,
        enabled.try { |e| {now_enabled, e} unless e == now_enabled },
        sandbox.try { |s| {now_sandbox, s} unless s == now_sandbox },
        wanted_bypass.try { |b| {now_bypass, b} unless b.sort == now_bypass.sort })
    end

    # Replace the whole scope with `rules` (and the flags given) in one store transaction —
    # see `Store#sync_scope_rules`. Every rule must already be valid (`Scope.valid?`, a member
    # of KINDS); the caller validates the document and refuses it whole. Returns the diff that
    # was applied, or nil when the store did not commit.
    def sync(rules : Array({String, String, String})?, enabled : Bool? = nil, sandbox : Bool? = nil,
             bypass : Array(String)? = nil) : SyncDiff?
      @write_mutex.synchronize do
        diff = sync_diff(rules, enabled, sandbox, bypass)
        return diff if diff.none?
        settings = [] of {String, String}
        diff.enabled.try { |(_, to)| settings << {SETTING_ENABLED, to ? "1" : "0"} }
        diff.sandbox.try { |(_, to)| settings << {SETTING_SANDBOX, to ? "1" : "0"} }
        diff.bypass.try { |(_, to)| settings << {SETTING_BYPASS, to.to_json} }
        return nil unless @store.sync_scope_rules(rules.try(&.uniq), settings)
        reload
        diff.add.each { |(k, t, p)| ConfigLog.record(@store, "scope_add", "scope rule added — #{k} #{t} #{p.inspect}") }
        diff.remove.each { |r| ConfigLog.record(@store, "scope_remove", "scope rule removed — #{r.kind} #{r.match_type} #{r.pattern.inspect}") }
        diff.enabled.try { |(_, to)| ConfigLog.record(@store, "scope_lens", "scope lens turned #{to ? "on" : "off"}") }
        diff.bypass.try do |(_, to)|
          ConfigLog.record(@store, "scope_bypass", "bypass hosts set — #{to.empty? ? "none" : to.join(", ")}")
        end
        diff.sandbox.try do |(_, to)|
          ConfigLog.record(@store, "sandbox", "sandbox turned #{to ? "ON — out-of-scope traffic is now blocked" : "off — out-of-scope traffic is no longer blocked"}")
        end
        diff
      end
    end

    # Returns whether the persisted enabled flag committed, exactly as `enable`/`disable`
    # below and `toggle_sandbox` above already do. It used to answer `Nil`, so its one caller
    # (`Runner#scope_toggle_lens`) had nothing to check and announced the new lens state over a
    # write the store had refused — the in-memory flag flips either way, and the next `reload`
    # (the TUI's data_version poll, which moves every few seconds even on an idle project)
    # reverts it to the disk value it never reached. That is the same failure
    # `report_sandbox_write` was written for one gate over, and MCP's `set_scope_enabled` and
    # `gori run project scope enable` both already confirm this write before reporting it.
    def toggle : Bool
      @write_mutex.synchronize { set_enabled(!@mutex.synchronize { @enabled }) }
    end

    # Returns whether the persisted enabled flag committed (false = store busy/locked).
    def enable : Bool
      @write_mutex.synchronize { set_enabled(true) }
    end

    # Returns whether the persisted enabled flag committed (false = store busy/locked).
    def disable : Bool
      @write_mutex.synchronize { set_enabled(false) }
    end

    # Re-read rules + the enabled/sandbox flags from the store after an EXTERNAL change —
    # another process (`gori run project scope add/rm`) or another instance's TUI writing
    # to the SAME db. Mirrors Rules#reload: every other piece of code already holds a
    # reference to THIS object (Sitemap, Interceptor, Probe, the Sandbox gate…), so
    # refreshing it in place is enough — no additional wiring needed. Pulled by the TUI's
    # data_version poll (Runner#apply_external_change) and headless capture's periodic
    # reload fiber (App#spawn_reload_loop), the same two call sites Rules#reload already
    # has.
    def reload : Nil
      # All three store reads run OUTSIDE @mutex, then swap together — this is called on a
      # TIMER (the TUI data_version poll, headless capture's reload fiber), so doing them
      # under the hot-path lock stalled every proxied request on each tick for as long as
      # the store took to answer.
      # And as ONE read (`Scope.snapshot`): read one by one, a `scope sync` committing between them
      # paired the old rules with the new sandbox flag or bypass list for a reload period.
      fresh, enabled, sandbox, bypass, generation = Scope.snapshot(@store)
      @mutex.synchronize do
        assign_rules(fresh)
        @enabled = enabled
        @sandbox = sandbox
        @bypass = bypass
        @generation = generation
      end
    end

    # A regex pattern must compile — the SQLite REGEXP callback and the proxy hot path
    # both call `Regex.new` and would otherwise raise. host/string patterns always valid.
    # nil when (match_type, pattern) is a storable scope rule; otherwise a human-readable
    # reason. The SINGLE validation chokepoint: Scope#add / #update — and therefore EVERY
    # write path (the TUI popup via ProjectView#commit_scope_rule, `gori run project scope
    # add`, the History add-host quick-action) — gate on Scope.valid?, defined below in
    # terms of this, so a rejection here keeps a dead rule out of the store regardless of
    # which entry point created it.
    # `kind` is validated by `add`/`update` against KINDS rather than here, since this
    # function answers about the (match_type, pattern) pair its callers show the operator. A
    # stored `"Include"` would be neither `include?` nor `exclude?`: counted by `size` and
    # drawn in the SCOPE card, but read as ZERO includes by `matches_url_unlocked?`, which
    # then passes everything. Every write path checks KINDS itself today (MCP, `gori run
    # project scope add`/`update`, and the TUI overlay, which can only index into KINDS), so
    # the guard closes no live hole — same argument, and same next-caller guarantee, as the
    # match_type `else` arm below.
    #   match_type — must be one of TYPES. This case had no `else`, so any other string fell
    #           through to nil and `valid?` said yes: `Scope#add` stored it, and `Rule#matches?`
    #           (whose own `case` DOES end in `else false`) then never matched it. A typo'd
    #           `exclude strng logout` was listed in the operator's scope and silently excluded
    #           nothing — fail-OPEN on the exclude gate, and precisely the "silent dead rule"
    #           the host:port check below exists to prevent. Every write path happens to check
    #           membership itself today (MCP `tools/scope.cr`, `gori run project scope
    #           add`/`update`, and the TUI overlay, which can only cycle an index into TYPES),
    #           so this closes no live hole — it makes the guarantee this comment already
    #           claimed actually hold for the next caller.
    #   regex — must compile (the SQLite REGEXP callback + the proxy hot path both call
    #           Regex.new and would otherwise raise).
    #   host  — must be a BARE host: no scheme, path, userinfo, query/fragment or whitespace
    #           (host_pattern_shape_error), and no :PORT. A host rule matches the BARE host on
    #           any port (Rule#host_match? compares the port-less host, and the scope URL built
    #           by request_url carries no port for origin-form flows), so "127.0.0.1:9091" or
    #           "https://acme.test/admin" could NEVER match and would sit in the store as a
    #           silent dead rule.
    def self.validation_error(match_type : String, pattern : String) : String?
      case match_type
      when "host"
        if e = host_pattern_shape_error(pattern)
          e
        elsif host_pattern_has_port?(pattern)
          "host rule must not include a port — a host rule already matches every port; " \
          "use the bare host #{host_without_port(pattern).inspect} (matches any port)"
        end
      when "string"
        nil
      when "regex"
        regex_error(pattern).try { |why| "invalid regex (failed to compile: #{why})" }
      else
        "unknown match type #{match_type.inspect} (expected #{TYPES.join(", ")})"
      end
    end

    # A rule is storable ⇔ validation finds no problem. Kept as the boolean the existing
    # callers use (Scope#add/#update gate, the overlay's Save-button + commit path).
    def self.valid?(match_type : String, pattern : String) : Bool
      validation_error(match_type, pattern).nil?
    end

    # Can the host of a captured flow be a host rule as it stands? Not with a `*`: any page can
    # make the browser ask for `http://*/`, and as a rule that covers every host there is.
    def self.captured_host_rule?(host : String) : Bool
      !host.empty? && !host.includes?('*') && valid?("host", host)
    end

    # A host rule covers the names under it too, so one label from a captured flow (`com`) can
    # cover a whole top-level domain. `localhost` holds only this machine.
    def self.one_label?(host : String) : Bool
      bare = HostPattern.normalize(host)
      bare != "localhost" && !bare.includes?('.') && !bare.includes?(':')
    end

    # Characters a request host can NEVER contain, so a host-type pattern carrying one can
    # never fire. Deliberately a BLACKLIST, not a hostname whitelist: an IDN target typed in
    # its unicode form, or a name with an underscore, is the operator's business — only the
    # shapes that are provably dead are rejected.
    HOST_PATTERN_FORBIDDEN = {'/', '\\', '?', '#', '@'}

    # A host rule matches the BARE host of a request (Rule#host_match? / host_cond both
    # compare against the `host` column alone), so a pattern carrying a scheme, a path,
    # userinfo, a query/fragment or whitespace is a rule that matches NOTHING while sitting
    # in the operator's scope list looking configured. That is worse than a typo in both
    # directions: a dead INCLUDE under the Sandbox blocks ALL traffic while `include_count`
    # stays non-zero, so even the "blocks everything" warning stays quiet; a dead EXCLUDE
    # fails OPEN and carves out nothing. Same silent-dead-rule failure the :PORT check below
    # prevents, and the same mistake that produces it — pasting a URL where a host goes.
    private def self.host_pattern_shape_error(pattern : String) : String?
      offender = pattern.each_char.find { |c| c.whitespace? || c.in?(HOST_PATTERN_FORBIDDEN) }
      return nil unless offender
      shown = offender.whitespace? ? "whitespace" : offender.to_s.inspect
      base = "host rule must be a bare host — #{pattern.inspect} contains #{shown}, " \
             "which a request host never does"
      if suggestion = host_from_urlish(pattern)
        "#{base}; use #{suggestion.inspect} (a host rule already matches every scheme, port and path)"
      else
        "#{base} (use a string or regex rule to match a URL)"
      end
    end

    # Best-effort "what the operator meant": the host of a URL-ish pattern, with the scheme,
    # userinfo, path/query/fragment and :PORT peeled off. nil when what's left still isn't
    # host-shaped (e.g. "acme.test admin", where guessing which half was meant would be
    # worse than saying nothing), so the message degrades to the plain complaint rather than
    # suggesting a pattern that is itself dead.
    private def self.host_from_urlish(pattern : String) : String?
      # `.scrub`: this only words a suggestion, and PCRE2 raises on a non-UTF-8 subject below.
      s = pattern.scrub.strip
      if i = s.index("://")
        s = s[(i + 3)..]
      end
      s = s.split(/[\/?#]/, 2).first
      if at = s.rindex('@')
        s = s[(at + 1)..]
      end
      return nil if s.empty?
      return nil if s.each_char.any? { |c| c.whitespace? || c.in?(HOST_PATTERN_FORBIDDEN) }
      s = host_without_port(s) if host_pattern_has_port?(s)
      HostPattern.bare(s).presence
    end

    # True ⇔ a host-type pattern carries an explicit :PORT suffix a host rule can never
    # match. Recognises "host:8080", "1.2.3.4:8080", "*.acme.test:8080" and bracketed
    # "[::1]:8080", while NOT flagging a bare IPv6 literal ("::1", "fe80::1") whose colons
    # form the address. A non-numeric suffix ("host:abc") is intentionally NOT flagged
    # here (out of the port scope of this check; still a dead rule but not this finding).
    private def self.host_pattern_has_port?(pattern : String) : Bool
      if pattern.starts_with?('[') # bracketed IPv6: [::1] or [::1]:port — the port follows ']'
        return false unless close = pattern.index(']')
        rest = pattern[(close + 1)..]
        return rest.starts_with?(':') && rest.size > 1 && rest[1..].each_char.all?(&.ascii_number?)
      end
      i = pattern.rindex(':')
      return false unless i && i < pattern.size - 1 # no ':' or nothing after it
      return false if pattern[0...i].includes?(':') # unbracketed IPv6 literal → no port
      pattern[(i + 1)..].each_char.all?(&.ascii_number?)
    end

    # True when `host_cond`'s NATIVE SQL spelling provably means the same thing as
    # `HostPattern::Compiled`. Three things part them, and the PATTERN is what this predicate
    # reads to decide which of the three can arise:
    #
    #   · non-ASCII — SQLite's built-in `lower()` folds ASCII only while Crystal's
    #     `String#downcase` folds all of Unicode, so a rule `äcme.test` matched a captured
    #     `ÄCME.test` in the live gate and nothing in History.
    #   · `{a,b}` — Crystal's `File.match?` reads brace alternation; SQLite's GLOB reads the
    #     braces literally. An include `*.acme.{test,dev}` matched three hosts live and none
    #     in History, and an exclude with braces carved out nothing in SQL — fail-OPEN on the
    #     display lens, the direction that matters.
    #   · a SURROUNDING bracket pair — how `HostPattern::Compiled` peels it (always for the
    #     exact/subdomain arm, only around an IPv6 `:` for a glob) is its own business, and a
    #     native GLOB that peeled differently would list flows in History the live gate
    #     treats otherwise. Gated on the bracket pair alone rather than "bracketed AND
    #     globbed": which of Compiled's two arms applies is exactly the thing not worth
    #     restating here.
    #
    # Anything else routes through `gori_host_match`, which IS HostPattern — so the fast path
    # stays native (host matching runs per row of every scope-filtered reload) and the shapes
    # it cannot spell have no second dialect at all. `?`, a non-surrounding `[…]` and an
    # unbalanced `[` were checked and agree between the two engines; `/ \ ? # @` and whitespace
    # can't reach a stored host pattern anyway (validation_error).
    #
    # The bound this trades for that fast path: the folding case can in principle be triggered
    # from the HOST side too, by a non-ASCII character whose Unicode lowercase IS ASCII (U+212A
    # KELVIN SIGN folds to `k`) sitting in a column an ASCII pattern reads. Deciding that per
    # ROW means the UDF on every row of every reload, for a host no DNS resolver would answer.
    #
    # An IPv4 ADDRESS pattern goes through the UDF too: the live gate folds every spelling of an
    # address (`IpFold`: `2130706433`, `[::ffff:127.0.0.1]`), and the host column keeps the one
    # the client sent, which a native `=` on the quad would not find. An IPv6 pattern (anything
    # with a `:`; a host rule names no port) goes through it for the same reason.
    def self.sql_native_host?(pattern : String) : Bool
      pattern.ascii_only? && !pattern.includes?('{') && !pattern.includes?('}') &&
        HostPattern.bare(pattern) == pattern && !pattern.matches?(/\A\d{1,3}(?:\.\d{1,3}){3}\z/) &&
        !pattern.includes?(':')
    end

    # The pattern with its :PORT stripped AND surrounding brackets peeled, for the
    # rejection message (only called when a port is present). "[::1]:9091" → "::1";
    # "127.0.0.1:9091" → "127.0.0.1". The bare form is the one host matching stores/compares,
    # so following the suggestion yields a rule that actually matches.
    private def self.host_without_port(pattern : String) : String
      if pattern.starts_with?('[') && (close = pattern.index(']'))
        return HostPattern.bare(pattern[0..close])
      end
      i = pattern.rindex(':')
      HostPattern.bare(i ? pattern[0...i] : pattern)
    end

    # Why the regex does not compile, or nil (the historical `valid?` body, now a helper of validation_error).
    private def self.regex_error(pattern : String) : String?
      Regex.new(pattern)
      nil
    rescue ex
      ex.message || ex.class.name
    end

    # Re-read the rules from the store after every mutation so in-memory == DB
    # (authoritative ids + UNIQUE dedup reflected). exec_task is synchronous, so the
    # just-written row is committed and visible to this pool read.
    # The rule list as the hot path sees it. Read under @mutex; the array is rebuilt rather
    # than edited in place, so a concurrent matcher reads either the whole old list or the
    # whole new one.
    private def rules_snapshot : Array(Rule)
      @mutex.synchronize { @rules }
    end

    # Re-read the rules and swap them in. The SELECT runs OUTSIDE @mutex — see the
    # constructor — and only the pointer swap is guarded.
    private def reload_rules : Nil
      fresh = Scope.load_rules(@store)
      @mutex.synchronize { assign_rules(fresh) }
    end

    # Swap in a new rule list and re-derive the include/exclude partition from it. The one
    # writer of @rules/@includes/@excludes — callers hold @mutex, so the three stay a
    # consistent triple for any concurrent matcher.
    private def assign_rules(fresh : Array(Rule)) : Nil
      @rules = fresh
      @includes = fresh.select(&.include?)
      @excludes = fresh.select(&.exclude?)
      @string_rules = fresh.any? { |r| r.match_type == "string" }
      @url_excludes = @excludes.any? { |r| !r.host_type? }
    end

    # The `url_down` the rule walk should be handed (callers hold @mutex). `url` itself when
    # no `string` rule exists: every other match type ignores the argument, so the verdict is
    # byte-identical and the copy is skipped. See @string_rules.
    private def url_down_unlocked(url : String) : String
      @string_rules ? url.downcase : url
    end

    # Flag writers: the in-memory field is swapped under @mutex (the hot path reads it
    # there), and the persisting write runs outside it. Callers hold @write_mutex, which is
    # what keeps a concurrent toggle from interleaving between the read and the write.
    #
    # Only a write that MOVED the flag is logged. `ConfigLog` is for changes — "recording an
    # attempt as a change would put a rule in the audit trail that never gated a single request"
    # is its own doc — and these two are written absolutely (`enable`, `enable_sandbox`, MCP
    # `set_sandbox{enabled}`) rather than as flips, so the commonest call is one that asks for
    # the state already in force. `Runner#scope_add_host` calls `enable` on EVERY batch add, so
    # an operator scoping twelve hosts over a session filled the Activity feed with "scope lens
    # turned on" lines for a lens that was already on — noise in the one place the operator goes
    # to find out what actually changed.
    #
    # Against the PERSISTED row, not against `@enabled`/`@sandbox`. Those are process-local and
    # a peer moves the flag without them (that is what `#reload`'s poll is for), so a memory
    # comparison would call a write that really did flip the stored flag a no-op and say nothing
    # — on the sandbox, silently, about the hard containment gate. The row is what every process
    # re-reads, so it is what "did this change anything" has to mean. One extra indexed read per
    # toggle, which is an operator gesture.
    private def set_enabled(value : Bool) : Bool
      @mutex.synchronize { @enabled = value }
      was = @store.setting(SETTING_ENABLED) == "1" # nil ⇒ false, the spelling `Scope.load` reads
      ok = @store.set_setting(SETTING_ENABLED, value ? "1" : "0")
      ConfigLog.record(@store, "scope_lens", "scope lens turned #{value ? "on" : "off"}") if ok && was != value
      ok
    end

    # The sandbox is the one setting here that changes what leaves the machine — it is the hard
    # containment gate, not a display lens — so it is the last one that should be able to move
    # without the log saying who moved it. Which cuts both ways: a no-op must not be logged AS a
    # move (a feed carrying "sandbox turned ON" three times for one enable is a feed an operator
    # cannot read the gate's history off), and a move must never be missed — so the comparison is
    # against the stored row, for the reason `set_enabled` above spells out.
    private def set_sandbox(value : Bool) : Bool
      @mutex.synchronize { @sandbox = value }
      was = @store.setting(SETTING_SANDBOX) == "1"
      ok = @store.set_setting(SETTING_SANDBOX, value ? "1" : "0")
      ConfigLog.record(@store, "sandbox", "sandbox turned #{value ? "ON — out-of-scope traffic is now blocked" : "off — out-of-scope traffic is no longer blocked"}") if ok && was != value
      ok
    end

    # The scope-matching URL for a live request: `scheme://host` + `target`, UNLESS
    # `target` is already ABSOLUTE-FORM (`http://host[:port]/path`) — the wire shape
    # every plain-HTTP forward-proxy request arrives in (curl -x, a browser proxying
    # a non-TLS site, a hand-written `send_request` `raw` template, …). Concatenating
    # scheme://host onto an already-absolute target doubles it into
    # `http://hosthttp://host/path`, which silently breaks any anchored or exact-match
    # string/regex scope rule for such requests (unanchored patterns still match — the
    # real target survives as a suffix — which is how this went unnoticed). This is the
    # in-memory twin of `QL::URL_EXPR_NO_PORT`; a live GATE (Interceptor, `Outbound`) asks
    # `Gori::Url.gate_url` instead, which keeps a slash-less target from running into the
    # host. The absolute-form check itself is Store::FlowRow.absolute_form?
    # (models.cr), also used by QL::URL_EXPR below, so a case-sensitivity fix only
    # needs to land in one place. Deliberately does NOT add the port the way FlowRow#url
    # does, so an origin-form target still builds the exact same URL every existing
    # Scope spec already agrees on.
    def self.request_url(scheme : String, host : String, target : String) : String
      # The rule itself moved to core `Gori::Url` (InterceptFilter's `url:` term needs it and
      # cannot require the store); this stays as the name its existing callers already use.
      Gori::Url.request_url(scheme, host, target)
    end

    # Class methods: they read the rule and nothing else, and `filter_sql` above is a class
    # method so the same assembly can run without an instance.
    private def self.rule_cond(rule : Rule) : {String, Array(DB::Any)}
      # An EXCLUDE reads the URL WITH its port, an INCLUDE without it — `QL::URL_EXPR_NO_PORT`
      # carries the whole argument, and `Interceptor`'s live gate splits the same way. In one
      # line: a carve-out has to be able to name a port (it could not, over TLS, and that
      # failed OPEN), and an allowlist entry never named one, so making it start to would put
      # every non-default-port origin out of scope. An exclude still ALSO reads the port-free
      # url, because the live gate asks it of both (`Interceptor#scope_allows?` /
      # `port_excluded?`, `Outbound#evaluate`): `exclude string "acme.test/logout"` blocks
      # `https://acme.test:8443/logout` live, so the lens must not list it as in scope.
      return url_cond(rule, QL::URL_EXPR_NO_PORT) if rule.include? || rule.match_type == "host"
      a, aa = url_cond(rule, QL::URL_EXPR)
      b, ba = url_cond(rule, QL::URL_EXPR_NO_PORT)
      {"(#{a} OR #{b})", aa + ba}
    end

    private def self.url_cond(rule : Rule, url_expr : String) : {String, Array(DB::Any)}
      case rule.match_type
      when "host"
        host_cond(rule.pattern)
      when "string"
        # Case-insensitive substring of the URL, through the SAME `downcase.includes?`
        # Rule#matches? runs (Store::ScopeMatch). The native spelling was
        # `lower(URL_EXPR) LIKE ?`, and SQLite's built-in `lower()` folds ASCII ONLY: a
        # rule `/über` matched a captured `/Über` in the live gate and nothing in History,
        # breaking the branch-for-branch parity this file's header promises. Nothing is
        # lost by going through the function: `URL_EXPR` concatenates a fresh string per
        # row for the old `lower(…) LIKE` to fold and scan, so there was no index to give
        # up — and a literal % / _ in the pattern now needs no LIKE escaping at all.
        {"gori_ci_contains(#{url_expr}, ?)", [rule.pattern] of DB::Any}
      when "regex"
        # Case-SENSITIVE (no lower()) to match Rule#matches? + the shard's REGEXP.
        {"#{url_expr} REGEXP ?", [rule.pattern] of DB::Any}
      else
        {"0", [] of DB::Any}
      end
    end

    private def self.host_cond(pattern : String) : {String, Array(DB::Any)}
      # A pattern the native spelling below cannot express faithfully is matched by the very
      # object Rule#host_match? uses (Store::ScopeMatch), so the two can't drift.
      return {"gori_host_match(host, ?)", [pattern] of DB::Any} unless Scope.sql_native_host?(pattern)
      # Peel brackets so a "[::1]" rule compares against the bare "::1" the host column
      # stores — matches Rule#host_match?'s @pattern_host normalization (keeps SQL parity).
      pattern = HostPattern.bare(pattern)
      if pattern.includes?('*')
        {"lower(#{HOST_BARE}) GLOB ?", [pattern.downcase] of DB::Any}
      else
        d = pattern.downcase
        # The subdomain arm splices the host into a LIKE pattern, so its % / _ must be
        # escaped (keeping the literal leading `%.`) or a host like `a_b.test` would
        # match `aXb.test` in SQL but not in Rule#host_match? — breaking parity.
        {"(lower(#{HOST_BARE}) = ? OR lower(#{HOST_BARE}) LIKE ? ESCAPE '\\')",
         [d, "%.#{QL.like_escape(d)}"] of DB::Any}
      end
    end
  end
end
