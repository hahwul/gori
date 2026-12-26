require "sync/mutex"
require "sync/rw_lock"
require "../../fuzz/engine"

module Gori
  module Probe
    module Active
      # What the senders of one scan share, whatever host each of them talks to.
      class Wire
        def initialize
          @line = Sync::RWLock.new
          @turn = Sync::Mutex.new
        end

        # Send beside the others, then wait for a turn to judge the answer. That is a millisecond or
        # more of work on the thread the proxy runs on, which looks at its sockets again only
        # when nothing is left to run. Answers that came in together would all be judged first, so
        # each waits here for the sockets to be looked at once more.
        def share(&)
          answer = @line.read { yield }
          @turn.synchronize { Fiber.yield }
          answer
        end

        # Send while nothing else is out.
        def alone(&)
          @line.write { yield }
        end
      end

      # A sender on a shared `Wire`. A pipeline group (`RequestSmuggling`'s differential) can leave
      # part of a request between a front end and its back ends, and the next request to come
      # through answers for it. That could be one of gori's own, to another host behind the same
      # front end, and a rule would judge the answer. So nothing else goes out while a group does.
      class WireSender < Fuzz::Sender
        @hasty_sender : Time::Span -> Fuzz::Sender
        @hasty : {Time::Span, Fuzz::Sender}? = nil

        def initialize(origin : Fuzz::Origin, outbound : Outbound, http2 : Bool, verify : Bool,
                       @wire : Wire, *, overrides : Gori::HostOverrides?, **options)
          super(origin, outbound, http2, verify, **options, overrides: overrides)
          @hasty_sender = ->(wait : Time::Span) do
            Fuzz::Sender.new(origin, outbound, http2, verify, **options.merge(timeout: wait), overrides: overrides)
          end
        end

        def send(bytes : Bytes, verbatim : Array({Int32, Int32})?) : Repeater::Result
          @wire.share { super }
        end

        # The same, but waiting only `wait` for the answer. A pooled connection keeps the timeout it
        # was dialled with, so these go over one of their own.
        def send(bytes : Bytes, verbatim : Array({Int32, Int32})?, wait : Time::Span) : Repeater::Result
          @wire.share { hasty(wait).send(bytes, verbatim) }
        end

        private def hasty(wait : Time::Span) : Fuzz::Sender
          if (known = @hasty) && known[0] == wait
            return known[1]
          end
          @hasty.try(&.[1].close)
          sender = @hasty_sender.call(wait)
          @hasty = {wait, sender}
          sender
        end

        def close : Nil
          super
          @hasty.try(&.[1].close)
          @hasty = nil
        end

        def send_pipeline(requests : Array(Bytes), timeout : Time::Span? = nil) : Array(Repeater::Result)
          # Over HTTP/2 and HTTP/3 a group is single sends, each of which shares the wire.
          return super if http2? || http3?
          @wire.alone { super }
        end
      end
    end
  end
end
