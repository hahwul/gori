require "../../utf8"

module Gori
  module Probe
    module Active
      # Where in a script a name of the window (`location`, `parent`) is the script's own: in the block that
      # declares it, in the function whose parameter it is, and for `location` directly in a class, where it is
      # a field. A popup's `var top = (screen.height - 300) / 2` says nothing about the next function.
      class JsNames
        # How such a name is declared. The groups are a list of parameters.
        DECLARED = {"location", "self", "top", "parent", "opener"}.to_h do |name|
          {name, Utf8.tolerant(/\b(?:let|var|const)\s(?:\s*|[^;(){}]{0,200},\s*)#{name}\b|,\s*#{name}\s*=(?!=)|(\bfunction\b[^(){}]{0,80}\([^(){}]{0,200}(?<![\w$.])#{name}\b)|((?<![\w$.])#{name}(?:\s*|\b[^(){}]{0,200}\)\s*)=>\s*\{?)/)}
        end
        CLASS = Utf8.tolerant(/\bclass\b[^{}();]{0,120}\{/)

        # A `{…}`, with where the stretches start that end with it.
        private class Block
          getter starts = [] of Int32
          getter? of_class : Bool
          property from : Int32

          def initialize(@from, @of_class)
          end
        end

        # `parameter`: of the block that comes next. `window`: at the top of a script the name stays the window's,
        # whose `top` cannot be declared away.
        private record Declared, at : Int32, parameter : Bool, window : Bool

        # `code` is a script without its strings and comments.
        def initialize(code : String, name : String)
          @stretches = [] of {Int32, Int32}
          @blocks = [Block.new(0, false)]
          @parameters = [] of Int32
          declared = declarations(code, name)
          classes = name == "location" ? code.scan(CLASS).map(&.byte_end(0).-(1)).to_set : Set(Int32).new
          seen = 0
          code.to_slice.each_with_index do |byte, i|
            while (one = declared[seen]?) && one.at <= i
              declare(one, i)
              seen += 1
            end
            case byte
            when '{'.ord then open(i, classes.includes?(i))
            when '}'.ord then close(i) if @blocks.size > 1
            end
          end
          while block = @blocks.pop?
            finish(block, code.bytesize)
          end
        end

        def own?(at : Int32) : Bool
          @stretches.any? { |(from, to)| from <= at < to }
        end

        private def declarations(code : String, name : String) : Array(Declared)
          code.scan(DECLARED[name]).map do |m|
            arrow = !m[2]?.nil? && m[0].ends_with?('{')
            Declared.new(m.byte_begin(0), !m[1]?.nil? || arrow, name == "top" && m[0].starts_with?("var"))
          end
        end

        private def declare(one : Declared, at : Int32) : Nil
          if one.parameter
            @parameters << at
          elsif !(one.window && @blocks.size == 1)
            @blocks.last.starts << @blocks.last.from
          end
        end

        private def open(at : Int32, of_class : Bool) : Nil
          outer = @blocks.last
          @stretches << {outer.from, at} if outer.of_class?
          block = Block.new(at, of_class)
          block.starts.concat(@parameters)
          @parameters.clear
          @blocks << block
        end

        private def close(at : Int32) : Nil
          finish(@blocks.pop, at)
          @blocks.last.from = at if @blocks.last.of_class?
        end

        private def finish(block : Block, at : Int32) : Nil
          block.starts.uniq.each { |from| @stretches << {from, at} }
          @stretches << {block.from, at} if block.of_class?
        end
      end
    end
  end
end
