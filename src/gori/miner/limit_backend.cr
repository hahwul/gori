require "../fuzz/engine"
require "../pacing"
require "./types"

module Gori::Miner
  # A rate-limited answer (429, or 503 naming `Retry-After`) is the origin talking about the
  # CLIENT, not the candidate. Read as a response it is a Status diff on every probe: the bucket
  # bisects down to its names and each confirm round agrees, so a limiter that trips mid-run
  # reported the rest of the wordlist as Confirmed parameters (measured: 306 of 434, 1115
  # requests, `0 errors`). It becomes an errored send here, after the run-wide back-off it asked
  # for, so both retry loops re-send it within `retries` and never judge it — the rule
  # `Discover::Engine#unless_limited` already holds.
  #
  # A decorator for the reason `HookBackend` is one: calibration, bucket probes and confirm
  # rounds all leave through `@backend.send`, and all three share this one back-off clock.
  class LimitBackend < Fuzz::WrapperBackend
    include Gori::Pacing

    ERROR_PREFIX = "rate limited"

    # A stop ended the back-off wait: nothing was sent, so the names stay untested and uncounted.
    STOPPED_ERROR = "stopped while waiting out a rate limit"

    # Set by the engine once it can close over its own stop flag.
    property stopped : Proc(Bool) = -> { false }

    def initialize(@inner : Fuzz::Backend, @config : Config)
    end

    def stopped? : Bool
      @stopped.call
    end

    def send(bytes : Bytes, verbatim : Array({Int32, Int32})?) : Repeater::Result
      return Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, STOPPED_ERROR) unless wait_backoff
      raw = @inner.send(bytes, verbatim)
      return raw unless wait = limited_wait(raw, @config.retry_pause)
      back_off(wait)
      Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64,
        "#{ERROR_PREFIX} (HTTP #{raw.response.try(&.status)})")
    end
  end
end
