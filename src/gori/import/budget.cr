require "json"

module Gori
  module Import
    # How much one import file may turn into. A shared value (a variable, an inherited token, a
    # `$ref`'d example) is written once and copied wherever it is named, so the output is the
    # PRODUCT of two parts of the file: 65 KB became 3 GB. Two ceilings, because one request can
    # hold all the copies or many requests a few each.
    class Budget
      # Bytes the copies may add to ONE request, over all of its fields: the entry is skipped.
      MAX_ENTRY = 16 * 1024 * 1024

      # Bytes the whole import may hold beyond the size of its source, so an export that only
      # states its requests never comes near it, however large: the import is refused.
      MAX_GROWTH = 128 * 1024 * 1024

      # The second ceiling. A per-entry rescue raises it again (`Pace::Cancelled` too) rather than
      # skip the entry: every entry after it would only spend more.
      class Exceeded < Gori::Error
      end

      @left : Int64
      @entry : Int64 = MAX_ENTRY.to_i64

      def initialize(source_bytes : Int, @growth : Int32 = MAX_GROWTH)
        @left = source_bytes.to_i64 + @growth
      end

      def start_entry : Nil
        @entry = MAX_ENTRY.to_i64
      end

      # `added` bytes are about to be copied into the current entry in place of `removed` ones.
      # The block words the skip's reason, for a caller that can name what is being copied.
      def charge(added : Int, removed : Int = 0, & : -> String) : Nil
        spend(added)
        @entry -= added.to_i64 - removed
        raise Gori::Error.new(yield) if @entry < 0
      end

      def charge(added : Int, removed : Int = 0) : Nil
        charge(added, removed) { "the request would expand past #{MAX_ENTRY} bytes (a large value it uses many times)" }
      end

      # Bytes the import holds or reads again outside any one entry's copies.
      def spend(bytes : Int) : Nil
        @left -= bytes
        return if @left >= 0
        raise Exceeded.new("the import would expand to over #{@growth // (1024 * 1024)} MB more than its source " \
                           "(a value shared between requests is too large or used too often)")
      end

      def spend(pair : Builder::FlowPair) : Nil
        spend(pair.request.head.size + (pair.request.body.try(&.size) || 0))
      end

      # `value` as JSON, charged while it is written: a tree can hold one large value many times.
      def json(value) : String
        write_json(value) { |n| charge(n) }
      end

      # The same for a document rather than an entry of one.
      def document(value) : String
        write_json(value) { |n| spend(n) }
      end

      private def write_json(value, &meter : Int32 ->) : String
        io = Sink.new(meter)
        value.to_json(io)
        io.to_s
      end

      private class Sink < IO::Memory
        def initialize(@meter : Int32 ->)
          super()
        end

        def write(slice : Bytes) : Nil
          @meter.call(slice.size)
          super
        end
      end
    end
  end
end
