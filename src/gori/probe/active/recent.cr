module Gori
  module Probe
    module Active
      # The last few results of a costly pure function, most recently used last. A differential rule
      # reads one answer again at every `stop_after?` and once more for its verdict, and an endpoint
      # that ignores a parameter answers every probe of it with the same page.
      #
      # Exact: a key is compared, never hashed. Not for a function that can yield the fiber.
      class Recent(K, V)
        def initialize(@keep : Int32)
          @entries = Array({K, V}).new(@keep)
        end

        def fetch(key : K, & : -> V) : V
          if at = @entries.rindex { |(k, _)| k == key }
            entry = @entries.delete_at(at)
            @entries << entry
            return entry[1]
          end
          value = yield
          @entries.shift if @entries.size >= @keep
          @entries << {key, value}
          value
        end

        # The latest result that the block takes, whatever its key.
        def find(& : V -> Bool) : V?
          @entries.reverse_each { |(_, value)| return value if yield value }
          nil
        end
      end

      # What origins have said no to, for a while: a rule that every resource of an origin would lead to
      # the same question does not repeat it. Lost with the process, and never proof of anything but that
      # asking again is a waste.
      class Remembered(K)
        KEEP     = 500
        KEEP_FOR = 10.minutes

        def initialize
          @since = {} of K => Time::Instant
        end

        def includes?(key : K) : Bool
          @since[key]?.try { |since| since.elapsed < KEEP_FOR } || false
        end

        def <<(key : K) : self
          @since.delete(key)
          @since[key] = Time.instant
          @since.shift if @since.size > KEEP
          self
        end

        def clear : Nil
          @since.clear
        end
      end
    end
  end
end
