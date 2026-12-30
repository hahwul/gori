require "./message_guard"

module Gori
  module Probe
    module Passive
      # A message handler with everything it takes from its event written out: `({data:t,origin:n})=>{…t.type…n…}`
      # and `var t=JSON.parse(e.data)` read as `e.data.type` and `e.origin`. What a name stands for is then told
      # by one pattern and not by one per way of spelling it. `known` is false where a name of the sender could
      # not be followed, and `renamed` true where one was.
      record MessageEvent, body : String, param : String, known : Bool, renamed : Bool do
        # The event of a handler that takes it apart in its parameter.
        EVENT = "$ev"

        # `({data:t,origin:n}) => {` at the end of what registers the handler.
        class_getter taken : Regex { Utf8.tolerant(/\(\s*+(\{(?:[^{}()]|\{[^{}()]*+\}){0,200}+\})\s*+(?:,[^(){}]{0,80}+)?\)\s*+(?:=>\s*+)?\{?\s*+\z/) }

        # `null==e?void 0:e.data`, for a name of its own.
        class_getter lowered_name : Regex { Utf8.tolerant(/null\s*===?\s*([\w$]++)(?:\s*\|\|\s*void 0\s*===?\s*\1(?![\w$]))?\s*\?\s*void 0\s*:\s*(?=\1(?![\w$]))/) }
        # `(e.data)`, which is what is left of one. Group 1 is what makes it a call or a condition.
        class_getter bracketed : Regex { Utf8.tolerant(/(?:((?<![\w$])(?!(?:return|typeof|case)\b)[\w$]++|[)\]])\s*+)?\(\s*+([\w$]++\??\.data(?:\??\.[\w$]++)?)\s*+\)/) }
        # `t=e.data`, `t=JSON.parse(e.data)`, `t="string"==typeof e.data?JSON.parse(e.data):e.data`, `o=e.origin||e.originalEvent.origin`.
        class_getter given : Regex do
          member = %q((?<event>[\w$]++)(?:\s*+\??\.\s*+originalEvent)?\s*+\??\.\s*+(?<what>data|origin|source)\b)
          same = %q(\k{event}(?:\s*+\??\.\s*+originalEvent)?\s*+\??\.\s*+\k{what}\b)
          is_text = %q(["']string["']\s*===?\s*typeof\s+[\w$.]{1,40}|typeof\s+[\w$.]{1,40}\s*===?\s*["']string["'])
          asked = %q((?:(?<asked>[^;:,{}()?]{1,80}&&)\s*+|(?:IS_TEXT)\s*\?\s*)?).sub("IS_TEXT", is_text)
          Utf8.tolerant(/(?<![\w$.])(?<name>[\w$]++)\s*+=(?![=>])\s*+#{asked}(?:JSON\s*\.\s*parse\(\s*+)?#{member}(?<of>\s*+\??\.\s*+[\w$]++)?\s*+\)?(?<then>\s*+\??\.\s*+[\w$]++)?(?:\s*+(?:\|\||:)\s*+(?:#{same}|\{\s*\}|""|''))?\s*+(?=[;,\n})]|\z)/)
        end
        # `{data:t,origin:n}=e`, `{type:t}=e.data`. The groups are the names, the event and its message.
        class_getter apart : Regex { Utf8.tolerant(/(\{(?:[^{}()]|\{[^{}()]*+\}){0,200}+\})\s*+=(?![=>])\s*+([\w$]++)(\s*+\??\.\s*+data\b)?\s*+(?=[;,\n}]|\z)/) }
        # `let ` or `const n=f(e,{a:1}),` in front of one.
        class_getter declaring : Regex { Utf8.tolerant(/\A(?>.*(?<![\w$.])(?:var|let|const)(?![\w$]))(?:[^;(){}\[\]]|\((?:[^()]|\([^()]*+\))*+\)|\{(?:[^{}]|\{[^{}]*+\})*+\}|\[[^\[\]]*+\])*+\z/m) }
        class_getter taken_name : Regex { Utf8.tolerant(/(?<![\w$])([\w$]++)\s*+(?=[,}=])/) }
        # `e&&`, `e.data&&`
        class_getter there : Regex { Utf8.tolerant(/\A\s*+([\w$]++)(?:\s*+\??\.\s*+data)?\s*+&&\z/) }
        class_getter one : Regex { Utf8.tolerant(/\A\s*+([\w$]++)\s*+(?::\s*+([\w$]++)\s*+)?(?:=(?!=)[\s\S]*+)?\z/) }
        class_getter nested : Regex { Utf8.tolerant(/(?<![\w$])data\s*+:\s*+(\{[^{}]*+\})/) }
        # What is left of a declaration whose names are written out.
        class_getter emptied : Regex { /\b(?:var|let|const)\s[\s0,]*+;/ }
        MAX_NAMES = 12

        # Does the body keep the origin or the window of an event under another name?
        def self.keeps_sender?(body : String) : Bool
          body.scan(given).any?(&.["what"].!=("data")) || body.scan(apart).any?(&.[1].matches?(sender_member))
        end

        class_getter sender_member : Regex { /\b(?:origin|source)\b/ }

        def self.read(body : String, param : String?) : MessageEvent
          Reader.new(body, param || "").read
        end

        # The names of a handler: those it declares, how often it gives each one a value, and those that a
        # function in there has for a parameter. Read once, where a handler has a dozen of them to ask about.
        private class NamesIn
          getter declared : Set(String) { read_declared }
          @given : Hash(String, Int32)?
          @parameters : Set(String)?

          def initialize(@body : String)
          end

          # Is `name` given a value `times` over, and is it no parameter?
          def one_value?(name : String, times : Int32) : Bool
            given = @given ||= @body.scan(NamesIn.value).map(&.[1]).tally
            given.fetch(name, 0) <= times && !(@parameters ||= read_parameters).includes?(name)
          end

          class_getter value : Regex { Utf8.tolerant(/(?<![\w$.])([\w$]++)\s*+=(?![=>])/) }
          class_getter arrow : Regex { Utf8.tolerant(/(?<![\w$.])([\w$]++)\s*+=>/) }
          class_getter parameters : Regex { Utf8.tolerant(/(?:\bfunction\b\s*[\w$]*\s*|(?<=[,(=]))\(([^()]{1,200})\)\s*(?:=>|\{)/) }
          class_getter word : Regex { Utf8.tolerant(/(?<![\w$.])[\w$]++/) }
          class_getter declaration : Regex { Utf8.tolerant(/(?<![\w$.])(?:var|let|const)\s++/) }
          class_getter declares : Regex { Utf8.tolerant(/\A\s*+([\w$]++)\s*+(?=[=,;\n)]|\z)/) }

          private def read_parameters : Set(String)
            found = @body.scan(NamesIn.arrow).map(&.[1]).to_set
            @body.scan(NamesIn.parameters) { |m| m[1].scan(NamesIn.word) { |name| found << name[0] } }
            found
          end

          # `t` and `n` of `var t=f(a,b),n;`.
          private def read_declared : Set(String)
            found = Set(String).new
            bytes = @body.to_slice
            read = members = 0
            @body.scan(NamesIn.declaration) do |m|
              break if (read += 1) > MAX_DECLARATIONS
              each_member(bytes, m.byte_end(0)) do |from, to|
                next if (members += 1) > MAX_MEMBERS
                NamesIn.declares.match(Utf8.text(bytes[from, to - from])).try { |name| found << name[1] }
              end
            end
            found
          end

          # A name past them is not followed.
          MAX_DECLARATIONS =  64
          MAX_MEMBERS      = 256

          # Yields each `t=…` of the declaration at `start`, as far as its brackets tell.
          private def each_member(bytes : Bytes, start : Int32, & : Int32, Int32 ->) : Nil
            depth = 0
            i = start
            while i < bytes.size
              case bytes[i]
              when '('.ord, '['.ord, '{'.ord then depth += 1
              when ')'.ord, ']'.ord, '}'.ord then depth -= 1
              when ','.ord
                if depth == 0
                  yield start, i
                  start = i + 1
                end
              when ';'.ord then break if depth == 0
              end
              break if depth < 0
              i += 1
            end
            yield start, {i + 1, bytes.size}.min
          end
        end

        # Follows the names of one handler.
        private class Reader
          def initialize(@body : String, @param : String)
            @names = {} of String => String
            @refused = Set(String).new
            @known = true
            @names_in = nil.as(NamesIn?)
          end

          def read : MessageEvent
            return MessageEvent.new(@body, @param, true, false) if @param.empty?
            if @param.starts_with?('{')
              @known = false unless take_apart(@param, EVENT, 0)
              @param = EVENT
            end
            undo_lowering if @body.includes?("void 0")
            follow_given
            follow_apart
            write_out unless @names.empty?
            body = @body.gsub(MessageEvent.bracketed) { |text, m| m[1]? ? text : text.sub('(', ' ').rchop(')') }
            MessageEvent.new(body, @param, @known, !@names.empty?)
          end

          private def undo_lowering : Nil
            @body = @body.gsub(MessageGuard.lowered) { |_, m| m[2]? || m[4] }.gsub(MessageEvent.lowered_name, "")
            @names_in = nil
          end

          private def names_in : NamesIn
            @names_in ||= NamesIn.new(@body)
          end

          # Only what the handler declares. A name from outside of it, `token=e.data.token`, keeps the message for
          # whoever reads it there.
          private def follow_given : Nil
            @body = @body.gsub(MessageEvent.given) do |text, m|
              next text unless m["event"] == @param && names_in.declared.includes?(m["name"])
              next text unless add(m["name"], "#{@param}.#{m["what"]}#{(m["of"]? || m["then"]?).try(&.gsub(/[\s?]/, ""))}", 1)
              # `t=n===HOST&&e.data` asks for more than the message.
              asked = m["asked"]?
              asked.nil? || MessageEvent.there.match(asked).try(&.[1].==(@param)) ? " " : " #{asked}0"
            end
          end

          private def follow_apart : Nil
            body = @body
            read = 0
            @body = body.gsub(MessageEvent.apart) do |text, m|
              next text unless m[2] == @param && (read += 1) <= MAX_NAMES && own_names?(m[1], body.byte_slice(0, m.byte_begin(0)))
              take_apart(m[1], m[3]? ? "#{@param}.data" : @param, 0) ? " 0" : text
            end
            @body = @body.gsub(MessageEvent.emptied, "") unless @names.empty?
          end

          # `({token:a}=e.data,go())` keeps the message for whoever reads the `a` outside.
          private def own_names?(pattern : String, before : String) : Bool
            MessageEvent.declaring.matches?(before) ||
              pattern.scan(MessageEvent.taken_name).all? { |m| names_in.declared.includes?(m[1]) }
          end

          # Every name of the pattern, or none.
          private def take_apart(pattern : String, whole : String, assigned : Int32) : Bool
            understood = true
            unless whole.ends_with?(".data")
              pattern = pattern.gsub(MessageEvent.nested) do |_, m|
                understood &&= take_apart(m[1], "#{whole}.data", assigned)
                "data:#{EVENT}"
              end
            end
            pattern[1...-1].split(',').each do |member|
              next if member.blank?
              m = MessageEvent.one.match(member)
              understood &&= !m.nil? && add(m[2]? || m[1], "#{whole}.#{m[1]}", assigned)
            end
            understood
          end

          # `assigned` is how often the body gives the name a value where it is this one.
          private def add(name : String, value : String, assigned : Int32) : Bool
            return true if name == EVENT
            ok = !@refused.includes?(name) && @refused.size < MAX_NAMES && @names.size < MAX_NAMES && !@names.has_key?(name) &&
                 names_in.one_value?(name, assigned)
            if ok
              @names[name] = value
            else
              @refused << name
              @known = false
            end
            ok
          end

          # A key of an object is no name.
          private def write_out : Nil
            names = @names.keys.join('|') { |name| Regex.escape(name) }
            @body = @body.gsub(Utf8.tolerant(/[{,]\s*+(?:#{names})\s*+:(*SKIP)(*FAIL)|(?<![\w$])(?<!(?<!\.\.)\.)(#{names})(?![\w$])/)) { |_, m| @names[m[1]] }
          end
        end
      end
    end
  end
end
