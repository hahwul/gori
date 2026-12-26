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

        private def count_value : Nil
          @pace.tick if (@values &+= 1) & 0xff == 0
        end

        private def parse_value
          count_value
          super
        end
      end

      # A folder's defaults or a request's environment can follow the
      # requests they apply to. Keep those fields in order, without building
      # trees for saved responses, scripts and UI settings.
      def collection(source : String, entries : String, fields : Array(String),
                     root_fields : Array(String) = [] of String) : JSON::Any
        CollectionParser.new(source, self, entries, fields).document(root_fields)
      end

      private class CollectionParser < JsonParser
        def initialize(source : String, pace : Pace, @entries : String, @fields : Array(String))
          super(source, pace)
        end

        def document(root_fields : Array(String)) : JSON::Any
          doc = node(root_fields, nested: true)
          check :EOF
          doc
        end

        private def node(fields : Array(String), *, nested : Bool) : JSON::Any
          return parse_value unless token.kind.begin_object?
          kept = {} of String => JSON::Any
          members(:end_object) do
            key = field_name
            if nested && key == @entries
              next_token
              kept[key] = entries
            elsif fields.includes?(key)
              next_token
              # A kept value can contain arbitrary keys of its own.
              kept[key] = parse_value
            else
              # Switch before reading the first token, even for a single
              # large string. The lexer still checks controls and escapes.
              @lexer.skip = true
              next_token
              discard
              @lexer.skip = false
            end
          end
          JSON::Any.new(kept)
        end

        private def entries : JSON::Any
          return parse_value unless token.kind.begin_array?
          items = [] of JSON::Any
          nested = @fields.includes?(@entries)
          members(:end_array) { items << node(@fields, nested: nested) }
          JSON::Any.new(items)
        end

        private def discard : Nil
          case token.kind
          when .begin_object?
            members(:end_object) do
              field_name
              next_token
              discard
            end
          when .begin_array?
            members(:end_array) { discard }
          else
            parse_value # Includes the parser's numeric range checks.
          end
        end

        private def field_name : String
          check :string
          key = token.string_value
          next_token
          check :colon
          key
        end

        # The same nesting limit and separators apply even to discarded
        # objects. Each child consumes one value, leaving its delimiter.
        private def members(close : JSON::Token::Kind, &) : Nil
          count_value
          nest do
            close.end_object? ? next_token_expect_object_key : next_token
            unless token.kind == close
              loop do
                yield
                break if token.kind == close
                check :comma
                close.end_object? ? next_token_expect_object_key : next_token
              end
            end
          end
          next_token
        end
      end
    end
  end
end
