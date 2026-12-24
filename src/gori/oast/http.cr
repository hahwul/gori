require "http/client"
require "uri"
require "../http_transport"
require "../time_slice"

module Gori::Oast
  # The outbound-HTTP seam every provider talks through. Abstracting it lets specs drive
  # register/poll with a scripted fake (no sockets) while production dials real servers.
  # OAST talks to THIRD-PARTY interaction servers outside the active-testing scope gate. The
  # production client follows configured upstream routing but skips target host overrides —
  # the same stance as the self-updater.
  # A failure PAST the dial: the connection was established, and then the transfer broke — a
  # reset, a truncated response, a silent peer, a body over the cap. Its own class because the
  # remedy is neither of the dial's: a CA bundle and a resolver are both wrong for a socket that
  # was already open, and so is "check your token" for a server that never answered (#1020).
  # `HttpTransport::Error` is the dial's half of the same split.
  class ExchangeError < Gori::Error
  end

  abstract class Http
    record Response, status : Int32, body : String

    abstract def request(method : String, url : String,
                         headers : Hash(String, String) = {} of String => String,
                         body : String? = nil) : Response
  end

  # Production client over the shared routed HTTP transport.
  # A fresh connection per call, keyed on the URL's own origin — the poll cadence is seconds,
  # not a hot path, and each provider may hit a different host. What carries over is the trust
  # store, which costs more to read than the rest of a poll put together.
  class HttpClient < Http
    TIMEOUT = 20.seconds

    # Hard ceiling on a single response body we will buffer. OAST talks to third-party interaction
    # servers whose content the rest of the engine already treats as adversarial (an interactsh-
    # class domain collects unsolicited scanner traffic); a hostile or broken one answering a poll
    # with a multi-gigabyte body would exhaust memory before any per-row cap applies, since TIMEOUT
    # bounds only time, not bytes. A poll response is base64 callback records — real ones are
    # kilobytes — so 16 MiB is orders past legitimate and still safe to hold.
    MAX_BODY = 16 * 1024 * 1024

    # Wall-clock ceiling on one whole request, from the TLS handshake to the last body byte (the
    # TCP connect has its own bound, never longer than this). TIMEOUT is per read and
    # MAX_BODY counts bytes, so neither stops a server that drips its head or body a byte at a
    # time inside TIMEOUT: MCP's single tool fiber, `gori run oast` and the TUI poller all
    # waited on it. A real register or poll is one round trip and a few kilobytes.
    EXCHANGE_BUDGET = TIMEOUT * 3

    @trust : OpenSSL::SSL::Context::Client?

    def initialize(@exchange_budget : Time::Span = EXCHANGE_BUDGET)
    end

    # This client takes no `verify_tls` knob, on any surface. `--insecure-upstream` / `-k` is for a TARGET with a
    # broken certificate (settings/network.cr says it must not relax a hop the operator did
    # not choose to inspect), and an interaction server is gori's own service traffic, like
    # the updater. A self-hosted collector on a private CA is what `SSL_CERT_FILE` is for.
    def request(method : String, url : String,
                headers : Hash(String, String) = {} of String => String,
                body : String? = nil) : Response
      # Provider endpoints are operator configuration, but they still cross Crystal's URI
      # parser with values that may be hand-edited. A malformed port can raise URI::Error or
      # ArgumentError, and an oversized one raises OverflowError before the transfer rescue
      # below is entered; catch all three so the TUI/CLI/MCP callers retain their normal
      # provider-error path.
      uri = begin
        URI.parse(url)
      rescue ex : URI::Error | ArgumentError | OverflowError
        raise Gori::Error.new("OAST: invalid URL #{url.inspect}: #{ex.message}")
      end
      host = uri.host
      raise Gori::Error.new("OAST: invalid URL #{url}") unless host
      # The deadline reaches the TLS handshake too, so a collector that drips that is held to
      # the same ceiling as one that drips its answer.
      client = begin
        Gori::HttpTransport.client(uri, verify_tls: true,
          connect_timeout: {TIMEOUT, @exchange_budget}.min, read_timeout: TIMEOUT,
          deadline: Time.instant + @exchange_budget, tls_context: trust_for(uri))
      rescue ex : Gori::HttpTransport::Error
        # Read the CA bundle again next time: it is what the operator is about to fix.
        @trust = nil if ex.kind.try(&.tls_verify?)
        raise ex.expired? ? deadline_error(method, host) : ex
      end

      hdrs = HTTP::Headers.new
      headers.each { |k, v| hdrs[k] = v }
      begin
        # Stream the body so an over-cap response is refused as it arrives — the non-streaming
        # `resp.body` would buffer the whole thing into memory first, which is the exhaustion this
        # guards against.
        status = 0
        payload = ""
        client.exec(method.upcase, request_target(uri), headers: hdrs, body: body) do |resp|
          status = resp.status_code
          payload = read_capped(resp.body_io, host)
        end
        # A close under a read can surface as an EOF rather than an error, and a short body
        # must not pass for a whole one. Asked of the watcher, not the clock: a response whose
        # last byte beat the deadline is whole, however close it ran.
        raise deadline_error(method, host) if Gori::HttpTransport.expired?(client)
        Response.new(status, payload)
      rescue ex : Gori::Error
        # Already worded by a layer that knows what broke — `HttpTransport::Error` names the
        # dial stage, `read_capped` names the cap. Re-wording either here would bury it.
        raise ex
      rescue ex
        # The deadline closed the socket under the read, so what surfaced is a closed stream;
        # the cause is the clock, and saying so keeps it apart from a reset.
        raise deadline_error(method, host) if Gori::HttpTransport.expired?(client)
        if ex.is_a?(IO::TimeoutError)
          raise ExchangeError.new("OAST: #{host} accepted the connection but did not answer " \
                                  "within #{TIMEOUT.total_seconds.round}s")
        end
        # Everything past the handshake: a reset, a truncated response, a body that is not what
        # the provider's reader expects. Naming the stage keeps it apart from the dial failures
        # above, whose remedies (a CA bundle, a resolver) are wrong for a connection that was
        # established and then broke (#1020).
        raise ExchangeError.new("OAST: the #{method.upcase} to #{host} failed after the " \
                                "connection was established: #{ex.message.presence || ex.class}")
      ensure
        client.close
      end
    end

    private def trust_for(uri : URI) : OpenSSL::SSL::Context::Client?
      return unless uri.scheme.try(&.downcase) == "https"
      @trust ||= Gori::HttpTransport.verifying_context
    end

    private def deadline_error(method : String, host : String) : ExchangeError
      ExchangeError.new("OAST: the #{method.upcase} to #{host} did not finish within " \
                        "#{@exchange_budget.total_seconds.round(1)}s — the server is answering too slowly")
    end

    # Read `io` fully into a String, raising once it would exceed MAX_BODY. A clean engine error
    # (the poller / CLI / MCP already surface it as a poll error) beats an out-of-memory kill.
    private def read_capped(io : IO, host : String) : String
      mem = IO::Memory.new
      buf = Bytes.new(64 * 1024)
      total = 0_i64
      reads = 0
      loop do
        reads += 1
        TimeSlice.tick(reads)
        n = io.read(buf)
        break if n == 0
        total += n
        if total > MAX_BODY
          raise ExchangeError.new("OAST: response body from #{host} exceeded #{MAX_BODY // (1024 * 1024)} MiB — refusing to buffer it")
        end
        mem.write(buf[0, n])
      end
      mem.to_s
    end

    private def request_target(uri : URI) : String
      rt = uri.request_target
      rt.empty? ? "/" : rt
    end
  end
end
