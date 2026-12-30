module Gori
  module Probe
    module Active
      # A response used as differential evidence must be a complete, non-timeout exchange. A
      # timed-out Result can still be `ok?` and can carry a plausible status/body prefix, but that
      # prefix is not a trustworthy baseline or bypass fingerprint. Keeping this predicate here
      # makes the safety boundary shared by the differential rules instead of letting one of them
      # forget the timeout half of the contract.
      module Evidence
        def self.complete?(result : Repeater::Result) : Bool
          result.ok? && !result.incomplete? && !result.timed_out?
        end

        # Statuses that a limiter, a timeout or a failing upstream sends in place of the answer.
        TRANSIENT = {408, 425, 429, 502, 503, 504}

        # An answer about the request itself. A control needs one: what a limiter says to the
        # control explains nothing about the leg before it, which it let through.
        def self.answered?(result : Repeater::Result) : Bool
          return false unless complete?(result)
          status = (result.response || Proxy::Codec::Http1.parse_response_head(result.head)).status
          !TRANSIENT.includes?(status)
        end

        private NOT_SENT = "not sent"

        # Holds the place of a follow-up that was not sent, so that an index still names its request.
        # Every rule reads it as a request that failed.
        UNSENT = Repeater::Result.new(Bytes.empty, nil, nil, 0_i64, NOT_SENT)

        def self.unsent?(result : Repeater::Result) : Bool
          result.error == NOT_SENT
        end

        # What is no answer to a parameter: not changed, another method, wait.
        REFUSED_AS_SUCH = {304, 405, 429}

        # Whether the server turned the request itself down (a parameter that does not parse, a line that
        # is too long, an id of nobody's, the way back to the form) where it had answered the captured
        # one with `captured`.
        def self.refused?(result : Repeater::Result, captured : Int32?) : Bool
          return false unless result.ok?
          status = (result.response || Proxy::Codec::Http1.parse_response_head(result.head)).status
          status != captured && status >= 300 && !REFUSED_AS_SUCH.includes?(status)
        end
      end
    end
  end
end
