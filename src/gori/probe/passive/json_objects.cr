require "json"

module Gori
  module Probe
    module Passive
      # The objects of a JSON text, innermost first, each as its scalar members in order: for a rule
      # that judges a field by the ones beside it. A text the body cap cut short gives up the members
      # read before the cut.
      module JsonObjects
        record Member, key : String, value : String, number : Bool = false do
          def number? : Bool
            number
          end
        end

        # How many objects one body may cost.
        MAX_OBJECTS = 5_000

        # What a server puts in front so that a `<script>` cannot load the answer.
        class_getter guard : Regex { Utf8.tolerant(/\A(?:\)\]\}',?|(?:for\s?\(;;\)|while\s?\((?:1|true)\));)\s*+/) }

        # An API description or a request collection: it prints an example under every name.
        class_getter described : Regex { Utf8.tolerant(/\A\s*+\{\s*+(?:"(?:\$schema|definitions|components|paths)"\s*+:|[\s\S]{0,2048}?"(?:openapi|swagger|asyncapi)"\s*+:\s*+"\d)|"schema"\s*:\s*"https?:\/\/schema\.getpostman\.com/) }

        # Every object until the block answers false.
        def self.each(text : String, &block : Array(Member) -> Bool) : Nil
          open = [] of Array(Member)
          begin
            pull = JSON::PullParser.new(text[0]?.in?('{', '[') ? text : text.sub(guard, ""))
            left = MAX_OBJECTS
            return unless walk(pull, open) { |members| (left -= 1) > 0 && block.call(members) }
          rescue JSON::ParseException
            open.reverse_each { |members| return unless block.call(members) }
          end
        end

        # False once the block has had enough.
        private def self.walk(pull : JSON::PullParser, open : Array(Array(Member)), &block : Array(Member) -> Bool) : Bool
          case pull.kind
          when .begin_object?
            members = [] of Member
            open << members
            pull.read_begin_object
            until pull.kind.end_object?
              key = pull.read_object_key
              case pull.kind
              when .string?, .int?, .float?
                # Kept before the parser steps on: past the last member it reads what follows the text.
                number = !pull.kind.string?
                members << Member.new(key, number ? pull.raw_value : pull.string_value, number)
                pull.read_next
              else return false unless walk(pull, open, &block)
              end
            end
            open.pop
            return false unless block.call(members)
            pull.read_end_object
          when .begin_array?
            pull.read_begin_array
            until pull.kind.end_array?
              return false unless walk(pull, open, &block)
            end
            pull.read_end_array
          else
            pull.read_next
          end
          true
        end
      end
    end
  end
end
