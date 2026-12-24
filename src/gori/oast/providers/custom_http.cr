require "base64"
require "json"
require "digest/sha256"
require "../crypto"

module Gori::Oast
  # "Bring your own OAST server": no registration, just GET an arbitrary JSON endpoint that
  # returns logged requests. Tolerant parsing so many self-hosted shapes work. Correlation
  # is by an `oid` nonce the user embeds in each payload (visible in the raw request).
  class CustomHttp < Provider
    def initialize(host : String, token : String? = nil)
      super(ProviderKind::CustomHttp, host, token)
    end

    def register(http : Http) : Session
      # No server-side state — the poll URL is the endpoint. Bind a session locally.
      Session.new(0_i64, ProviderKind::CustomHttp, base_url, Crypto.random_id(12), "",
        token: @token, registered: true)
    end

    # There is no third-party registration behind a custom-http session — `register` above mints
    # a correlation id locally and dials nothing — so "release the server-side state" has no
    # subject here. Saying so is not the same as the silent no-op every other provider used to
    # inherit: `Sessions.release` reads this as "nothing to release" and reports a clean
    # teardown, where a provider that DID register and cannot tear down (BOAST) is reported as
    # not released. The operator's own endpoint keeps logging either way, which is theirs to
    # stop.
    def server_state? : Bool
      false
    end

    def generate_payload(session : Session) : String
      sep = session.server_url.includes?('?') ? '&' : '?'
      "#{session.server_url}#{sep}oid=#{Crypto.random_id(10)}"
    end

    # This provider's nonce rides in a query parameter, not in the path or the host, so the
    # base implementation (last path segment / first host label) would return the endpoint's
    # path and match every payload it ever minted. Read back the `oid` this class writes.
    #
    # The fragment is cut FIRST, exactly as `Provider#payload_token` does: a `#` is never on
    # the wire (RFC 3986 §3.5 — the client strips it before sending), so a token carrying one
    # is a token no callback can ever contain, and this override is the only one that reads a
    # value from the END of the URL where a fragment can sit.
    def payload_token(payload : String) : String
      s = payload.strip
      s = s[0...s.index('#')] if s.index('#')
      idx = s.rindex("oid=")
      return super unless idx
      s[(idx + 4)..].split('&').first.downcase
    end

    # 204 is "nothing logged" — the shape a hand-rolled endpoint most often takes for an empty
    # buffer, and the same answer interactsh gives. Any OTHER non-200 RAISES rather than
    # reading as an empty poll: this is the operator's own server, so a 401 from a rotated
    # bearer token or a 502 from a restarted service is a fixable fault they must be told
    # about, not a quiet target.
    def poll(http : Http, session : Session) : Array(Interaction)
      resp = http.request("GET", session.server_url, custom_headers)
      return [] of Interaction if resp.status == 204
      unless resp.status == 200
        raise Gori::Error.new("custom-http poll: HTTP #{resp.status} #{snippet(resp.body)}")
      end
      interactions(items_array(parse_json(resp.body))) { |it| to_interaction(it) }
    end

    private def custom_headers : Hash(String, String)
      h = {} of String => String
      if (t = @token) && !t.empty?
        h["Authorization"] = "Bearer #{t}"
      end
      h
    end

    private def to_interaction(it : JSON::Any) : Interaction?
      return nil unless it.as_h?
      raw = field(it, "rawRequest", "raw_request", "body") || it.to_json
      uid = field(it, "id", "uuid", "reqId", "_id") || Digest::SHA256.hexdigest(raw)[0, 40]
      proto = (field(it, "protocol") || "http").downcase
      full = field(it, "host", "destination") || uid
      Interaction.new(uid, proto, field(it, "method"),
        field(it, "ip", "source", "remote_address"), full, raw, nil,
        parse_time(it["timestamp"]? || it["created_at"]?))
    end
  end
end
