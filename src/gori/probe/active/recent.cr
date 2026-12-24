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
      end
    end
  end
end
