require "json"

module Gori
  module Import
    # Gives the other fibers (the proxy, the store's writer, the TUI's frame) a turn while a file
    # is parsed, and ends the parse on a cancel.
    class Pace
      SLICE = 4.milliseconds # the slice `Store::QueryControl` uses for a cooperative read

      # Not a `Gori::Error`, so nothing reports it as the file's fault.
      class Cancelled < Exception
      end

      def initialize(@cancelled : (-> Bool)? = nil)
        @last = Time.instant
      end

      def tick : Nil
        return if Time.instant - @last < SLICE
        Fiber.yield
        raise Cancelled.new("import cancelled") if @cancelled.try(&.call)
        @last = Time.instant
      end

      # `JSON.parse`, ticking as it goes: a 50 MB collection is most of a second in one call.
      def json(source : String) : JSON::Any
        JsonParser.new(source, self).parse
      end

      private class JsonParser < JSON::Parser
        def initialize(source : String, @pace : Pace)
          @values = 0
          super(source)
        end

        private def parse_value
          @pace.tick if (@values &+= 1) & 0xff == 0
          super
        end
      end
    end
  end
end
