require "../fuzz/engine"
require "../limit_gate"
require "./types"

module Gori::Miner
  # A rate-limited answer (429, or 503 naming `Retry-After`) is the origin talking about the
  # CLIENT, not the candidate. Read as a response it is a Status diff on every probe: the bucket
  # bisects down to its names and each confirm round agrees, so a limiter that trips mid-run
  # reported the rest of the wordlist as Confirmed parameters (measured: 306 of 434, 1115
  # requests, `0 errors`). It becomes an errored send here, after the run-wide back-off it asked
  # for, so both retry loops re-send it and never judge it — the rule
  # `Discover::Engine#unless_limited` already holds.
  #
  # The waiting itself is `LimitGate`'s. `retries` counts sends that FAILED, and at one retry
  # each a third of a wordlist went untested on a target that was answering all along, so while
  # the target keeps letting something through a limited probe is re-sent for free (`patient?`).
  #
  # A decorator for the reason `HookBackend` is one: calibration, bucket probes and confirm
  # rounds all leave through `@backend.send`, and all three share this one back-off clock.
  class LimitBackend < Fuzz::WrapperBackend
    ERROR_PREFIX = "rate limited"

    # A stop ended the back-off wait: nothing was sent, so the names stay untested and uncounted.
    STOPPED_ERROR = "stopped while waiting out a rate limit"

    getter gate : LimitGate

    # Out of patience a limited probe is a failed one, within `retries`, and each of those still
    # waits a retry's pause.
    def initialize(@inner : Fuzz::Backend, config : Config)
      @gate = LimitGate.new(config.retry_pause, locked_out: config.retry_pause)
    end

    def send(bytes : Bytes, verbatim : Array({Int32, Int32})?) : Repeater::Result
      turn = LimitGate::Turn.new
      return Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, STOPPED_ERROR) unless @gate.enter(turn)
      raw = @inner.send(bytes, verbatim)
      unless raw.rate_limited?
        @gate.answered if raw.error.nil?
        return raw
      end
      @gate.hold(Pacing.asked_wait(raw), turn.window)
      Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64,
        "#{ERROR_PREFIX} (HTTP #{raw.response.try(&.status)})")
    end

    # Whether `err` is a rate limit the run is still waiting out: worth sending again without
    # spending one of the probe's `retries`. `refusals` is how often this probe was sent again
    # for it already.
    def patient?(err : String?, refusals : Int32) : Bool
      !!err.try(&.starts_with?(ERROR_PREFIX)) && @gate.patient?(refusals)
    end
  end
end
