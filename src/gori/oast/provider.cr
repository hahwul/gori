require "json"
require "uri"
require "digest/sha256"
require "./types"
require "./http"
require "./session"

module Gori::Oast
  # An OAST backend, bound to one configured endpoint (host + optional token). Five calls:
  #   register        — mint server-side state, return a fresh Session (once, at "listen").
  #   resume          — revive the server state of a Session restored from the store.
  #   generate_payload — LOCAL, no network: a fresh unique payload URL from a Session.
  #   poll            — fetch + normalize new interactions.
  #   deregister      — best-effort release of server state (never raises).
  #
  # generate_payload staying local is a load-bearing invariant: it lets the TUI mint a
  # payload to insert into a Repeater/Fuzzer request on the main fiber without a socket.
  abstract class Provider
    getter kind : ProviderKind
    getter host : String # the configured server/base URL
    getter token : String?

    def initialize(@kind : ProviderKind, @host : String, @token : String? = nil)
    end

    abstract def register(http : Http) : Session
    abstract def generate_payload(session : Session) : String

    # New interactions, OLDEST FIRST. The order is part of the contract, not an accident of
    # each server's API: every consumer treats a poll's result as chronological — the TUI
    # appends to a list it renders reversed, the store's rowid order IS the display order after
    # a reload, and `gori run oast` prints them as they come. A provider whose API answers
    # newest-first (webhook.site, which must ask for that page to see recent hits at all) flips
    # its batch back here rather than making three surfaces sort.
    #
    # A poll that CANNOT be answered raises. "Nothing came back" and "the server refused us"
    # are the two states an out-of-band listener must never conflate: a rotated token, an
    # expired webhook token or a rate limit would otherwise read exactly like a quiet target,
    # for as long as the operator left it running.
    abstract def poll(http : Http, session : Session) : Array(Interaction)

    # Re-arm a Session rebuilt from the store so its ALREADY-PLANTED payloads keep resolving.
    # This is what makes a delayed callback — the stored payload that only fires on a nightly
    # job, the back-office browser that opens the mail tomorrow — reachable at all: without it
    # a restart could only `register` a NEW correlation id, and every payload minted before it
    # was dead the moment the process exited.
    #
    # Default no-op, which is the honest answer for four of the five backends: webhook.site,
    # postbin, BOAST and custom-http keep (or never had) their state independently of us, so
    # polling the persisted correlation id is the whole of resuming. interactsh overrides —
    # ITS server drops a session on deregister or restart. Unlike `deregister`, this one MAY
    # raise: the operator asked for the session back, and a resume that quietly failed would
    # leave a listener that polls a correlation id the server has never heard of.
    def resume(http : Http, session : Session) : Nil
    end

    # Best-effort teardown. Default no-op; override where the server supports it. MUST NOT
    # raise (callers deregister during cleanup where an error is noise).
    #
    # A no-op here is not "the teardown succeeded" — it is "this build cannot tear this one
    # down", and `deregisters?` below is what tells the two apart. `Sessions.release` used to
    # read a silent return as success and answer `true`, so `gori run oast release` reported a
    # teardown that never left the process for four of the five backends.
    def deregister(http : Http, session : Session) : Nil
    end

    # Can this provider TELL its server to forget a session? False by default, so a backend
    # added without a teardown is honestly reported as one rather than inheriting a silent
    # success. Overridden true by the three that have a real delete API: interactsh
    # (`POST /deregister`), webhook.site (`DELETE /token/{uuid}`), postbin
    # (`DELETE /api/bin/{binId}`).
    #
    # BOAST is the one backend that registers server-side state and offers NO way to release
    # it: go-boast derives the id from the secret and keeps serving it. `release` says so
    # instead of pretending, because the operator's next move — rotate the BOAST secret, or
    # leave the engagement's listener collecting — depends entirely on knowing.
    def deregisters? : Bool
      false
    end

    # Does a poll take what it returns off the server? Then an interaction dropped on this side
    # is gone, where the others answer the next poll with it again. True for interactsh and
    # postbin.
    def hands_over_once? : Bool
      false
    end

    # Did `register` create state on a THIRD-PARTY server at all? True for four of the five.
    #
    # CustomHttp is "bring your own OAST server": its register mints a local correlation id and
    # never dials anything, so there is nothing on any server to release and a `release` that
    # refused would be as wrong as one that claimed a teardown. It is the only member of the
    # third state, and it exists so the two honest answers ("released" / "cannot be released")
    # stay honest.
    def server_state? : Bool
      true
    end

    # The per-payload NONCE inside a payload this provider minted — the substring that comes
    # back in an `Interaction`'s `full_id` / `raw_request` and is unique to ONE
    # `generate_payload` call. It exists so a caller that planted a payload somewhere and
    # walked away (the probe out-of-band bridge) can later tie an arriving callback back to
    # the exact request it came from, without knowing which provider minted it.
    #
    # `correlation_id` is NOT enough: it is per-SESSION, so every payload from one listener
    # shares it and any callback would match every outstanding probe. Four of the five
    # providers append their nonce as the last path segment or the first host label, which is
    # what this default reads; CustomHttp puts it in a query parameter and overrides.
    #
    # Lower-cased because the wire is case-insensitive on both sides that carry it: DNS labels
    # are, and a resolver doing 0x20 case randomization will echo a payload host back in mixed
    # case that never matches the bytes we minted. Every comparison against this value must
    # lower-case its own side too.
    def payload_token(payload : String) : String
      s = payload.strip
      s = s[0...s.index('#')] if s.index('#')
      # Path first: `…/{corr}/{nonce}` (webhook.site, postbin). Then the leading host label:
      # `{corr}{nonce}.oast.host` (interactsh) / `{nonce}.{corr}.host` (BOAST).
      seg = s.split('/').reject(&.empty?).last? || s
      seg = seg.split('?').first
      seg.split('.').first.downcase
    end

    # Build the right Provider for a configured (kind, host, token). The single dispatch
    # point shared by TUI/CLI/MCP.
    def self.build(kind : ProviderKind, host : String, token : String? = nil) : Provider
      case kind
      in .interactsh?   then Interactsh.new(host, token)
      in .custom_http?  then CustomHttp.new(host, token)
      in .webhook_site? then WebhookSite.new(host, token)
      in .boast?        then Boast.new(host, token)
      in .postbin?      then Postbin.new(host, token)
      end
    end

    # ---- shared helpers for the JSON providers ----

    # Every interaction of one poll. A provider answers with all it holds, and turning thousands
    # of them into rows is real work, so the TUI and the proxy get their turns in between (P6).
    protected def interactions(items : Array(JSON::Any), & : JSON::Any -> Interaction?) : Array(Interaction)
      out = [] of Interaction
      items.each_with_index do |item, i|
        TimeSlice.tick(i, after: 0)
        (yield item).try { |interaction| out << interaction }
      end
      out
    end

    # Parse a response body as JSON, or raise a clean engine error with a short snippet.
    protected def parse_json(body : String) : JSON::Any
      JSON.parse(body)
    rescue JSON::ParseException
      raise Gori::Error.new("OAST #{kind.label}: bad JSON response (#{snippet(body)})")
    end

    # The configured host as a normalized base URL (scheme forced to https when absent,
    # trailing slash trimmed).
    protected def base_url : String
      Provider.normalize_endpoint(@host)
    end

    # ONE home for that normalisation, because the TUI has to reproduce it exactly: a
    # session stores the normalised form ("https://oast.pro") while the provider row holds
    # whatever was typed ("oast.pro"), so the controller's "is this the same endpoint?"
    # comparison only works if both sides normalise identically. It had a byte-identical
    # copy whose comment already said it normalises "the way `Provider#base_url` does".
    #
    # `Url.absolute_form?`, not `starts_with?("http")`: schemes are case-insensitive
    # (RFC 3986 3.1), so a host typed `HTTPS://oast.pro` used to come back
    # `https://HTTPS://oast.pro`.
    def self.normalize_endpoint(url : String) : String
      h = url.strip.rstrip('/')
      Gori::Url.absolute_form?(h) ? h : "https://#{h}"
    end

    # The correlation id is spliced verbatim into every payload this session mints, and the
    # active probe rules then place that payload in a request to the operator's TARGET (inside a
    # DNS label, a URL path, a shell-breakout template). So it must be text that stays one inert
    # label or path segment wherever it lands. Every real backend fits: interactsh and custom-http
    # mint `Crypto.random_id`, webhook.site a hex uuid, postbin a `digits-digits` bin id, BOAST a
    # base32-ish id. It comes from a server's register answer or a stored row, never the operator,
    # so a value outside the set is refused rather than encoded (P7: the axis is provenance).
    CORRELATION_ID = /\A[A-Za-z0-9_-]{1,128}\z/

    def self.correlation_id_ok?(id : String) : Bool
      id.matches?(CORRELATION_ID)
    end

    # A session's `server_url` is the other half a payload is built from (the payload host, and
    # for custom-http the whole fetch URL). Held to an http(s) URL with a plain DNS name or IP
    # literal and only the URL characters that carry no meaning inside a double-quoted shell
    # word (no `$`, backtick, quote, backslash, whitespace or control byte).
    SERVER_URL_CHARS = /\A[A-Za-z0-9\-._~:\/?#\[\]@!&()*+,;=%]+\z/
    PLAIN_HOST       = /\A(?:[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?|\[[0-9A-Fa-f:.]+\])\z/

    def self.server_url_ok?(url : String) : Bool
      return false unless url.matches?(SERVER_URL_CHARS)
      uri = URI.parse(url)
      host = uri.host
      {"http", "https"}.includes?(uri.scheme.try(&.downcase)) && !host.nil? && host.matches?(PLAIN_HOST)
    rescue URI::Error | OverflowError # a port past Int32 raises from `URI.parse`
      false
    end

    # Why a saved provider host cannot be one, or nil when it can: a bare host[:port] (which
    # `normalize_endpoint` makes https) or an http(s) URL. The one check `oast providers
    # add/update` and MCP `create/update_oast_provider` share, so `not a url` or `ftp://x` is
    # refused when it is saved rather than at the listen that could never reach it.
    def self.endpoint_error(host : String) : String?
      h = host.strip
      ok = !(h.includes?("://") && !Gori::Url.absolute_form?(h)) && server_url_ok?(normalize_endpoint(h))
      ok ? nil : "invalid host #{host.inspect} (expected host[:port] or an http(s) URL)"
    end

    # A register answer's id, or a raise naming the provider: the one gate every backend whose
    # SERVER picks the id goes through.
    protected def checked_correlation_id(id : String) : String
      return id if Provider.correlation_id_ok?(id)
      raise Gori::Error.new("OAST #{kind.label} register: server returned an id outside [A-Za-z0-9_-] (#{snippet(id.inspect)})")
    end

    protected def json_headers : Hash(String, String)
      h = {"Content-Type" => "application/json"}
      if (t = @token) && !t.empty?
        h["Authorization"] = t
      end
      h
    end

    protected def auth_headers : Hash(String, String)
      h = {} of String => String
      if (t = @token) && !t.empty?
        h["Authorization"] = t
      end
      h
    end

    protected def snippet(body : String) : String
      body.size > 120 ? "#{body[0, 120]}…" : body
    end

    # A dedup key for an interaction whose server gave it no id of its own.
    #
    # It must be a function of the CONTENT, never of the clock or a PRNG. `unique_id` is the
    # only thing that folds a re-poll: `Poller`/`oast_poll`/`gori run oast` all keep a seen-set
    # of it, `oast_callbacks` enforces UNIQUE(session_id, provider_uid), and a resumed listener
    # seeds its set from the rows on file (`Sessions.seen_uids`). Three providers used
    # `Crypto.random_id(16)` here, which cannot dedup by construction: webhook.site and BOAST
    # both re-serve their whole buffer on every poll, so ONE interaction whose item carried no
    # `uuid` / `id` was re-announced — a fresh notification, a fresh pane row and a fresh
    # `oast_callbacks` insert — every POLL_INTERVAL for as long as the listener lived.
    #
    # Hashing the item is what interactsh and custom-http already do for the same reason (see
    # `Interactsh#to_interaction`), and it folds exact replays rather than multiplying them.
    protected def content_uid(*parts : String?) : String
      Digest::SHA256.hexdigest(parts.map(&.to_s).join('|'))[0, 40]
    end

    # First present value among `keys` as a String (numbers stringified, nulls skipped).
    protected def field(j : JSON::Any, *keys : String) : String?
      keys.each do |k|
        v = j[k]?
        next unless v
        case r = v.raw
        when String then return r
        when Nil    then next
        else             return r.to_s
        end
      end
      nil
    end

    # A JSON body's item list: a bare array, or the first present of data/requests/events.
    protected def items_array(json : JSON::Any) : Array(JSON::Any)
      if arr = json.as_a?
        return arr
      end
      # `JSON::Any#[]?` RAISES on anything that is neither a Hash nor Nil, so a self-hosted
      # endpoint answering `0` or `"ok"` with a 200 used to come out of `poll` as a stdlib
      # "Expected Hash for #[]?" rather than as "this body carries no interactions". Read the
      # object form only when there IS one — this is the deliberately tolerant provider.
      obj = json.as_h? || return [] of JSON::Any
      {"data", "requests", "events"}.each do |k|
        if a = obj[k]?.try(&.as_a?)
          return a
        end
      end
      [] of JSON::Any
    end

    # The named array of a JSON OBJECT body, or empty. Same hazard as `items_array`: a poll
    # body comes from a third-party server whose content this engine already treats as
    # adversarial, and a bare array (or a scalar) where an object was expected must read as
    # "no interactions", not as a crash the poller reports as a poll error.
    protected def array_field(json : JSON::Any, key : String) : Array(JSON::Any)
      json.as_h?.try(&.[key]?).try(&.as_a?) || [] of JSON::Any
    end

    # A monotonic-ish timestamp parse, tolerant of RFC3339 / epoch / missing → now.
    protected def parse_time(raw : JSON::Any?) : Time
      case v = raw.try(&.raw)
      when String
        Time.parse_rfc3339(v) rescue (Time.parse_utc(v, "%Y-%m-%dT%H:%M:%S") rescue Time.utc)
      when Int64, Int32
        # Scale-detect before constructing: `Time.unix` raises ArgumentError past
        # 315_537_897_599, and a millisecond epoch (~1.7e12) is three orders past that.
        # postb.in's `inserted` field is epoch MILLIseconds, so the shipped "Public
        # PostBin" preset raised on every callback — and Postbin#poll shifts
        # destructively, so the raise discarded interactions already consumed from the
        # bin. The String branch beside this one has always been rescue-guarded; this one
        # was the only unguarded field, because every other value routes through `field()`
        # and reaches that guarded path as a string.
        n = v.to_i64
        begin
          if n.abs >= 100_000_000_000_000 # microseconds
            Time.unix(n // 1_000_000)
          elsif n.abs >= 100_000_000_000 # milliseconds
            Time.unix_ms(n)
          else
            Time.unix(n)
          end
        rescue ArgumentError | OverflowError # Int64::MIN.abs overflows
          Time.utc
        end
      else
        Time.utc
      end
    end
  end
end

require "./providers/interactsh"
require "./providers/custom_http"
require "./providers/webhook_site"
require "./providers/boast"
require "./providers/postbin"
