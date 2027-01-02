require "./js_scan"

module Gori
  module Probe
    module Passive
      # What stands in front of a name in the URL that it is a part of.
      module JsScan
        # Is it plain that the name at `b` decides nothing of where its URL leads, since a path, a query or a host that has
        # ended stands in front of it: `base+"/x?q="+t`, `c?"https://example.com/"+t:"/"`, `f("/list","page",t)`? One that
        # is a `query` itself goes behind an address that the app keeps under a name (`base+q`). The value starts at `lo`.
        private def self.host_settled?(bytes : Bytes, twin : Twin, lo : Int32, b : Int32, *, query : Bool) : Bool
          i = b
          FRONT_LEVELS.times do
            front, i = front_text(bytes, twin, lo, i)
            return true if JsScan.settled_front.matches?(front) || (query && front.includes?(UNKNOWN))
            open, later = bracket_around(bytes, lo, i) || return false
            return true if settled_before?(bytes, twin, lo, open, i, later)
            i = bytes[open] == '('.ord ? chain_start(bytes, lo, open) : open
            i, text = receiver_text(bytes, twin, lo, i) || next
            return true if JsScan.settled_front.matches?(text)
          end
          false
        end

        # Brackets that are left around a name.
        FRONT_LEVELS = 4
        # What is joined in front of it in each.
        FRONT_PARTS = 8
        # Stands for what the code does not show.
        UNKNOWN = "\u0001"

        class_getter settled_front : Regex do
          host = %r{(?:https?:|\x01++(?:s?:)?)?[/\\]{2}[^/?#\\]++[/\\]}i
          # A file next to the page's own, but for an `http` that goes on.
          relative = %r{(?!https?\z)[\w.\-%~]++(?:/|\z)}i
          Utf8.tolerant(%r{[?#]|\A\s*+(?:/(?![/\\]|\z)|#{host}|\x01++[^/?#]*+/[^/\\]|#{relative}|(?:mailto|tel|sms|whatsapp|tg):)})
        end

        # What is joined in front of what stands at `b`, and where the first of it starts.
        private def self.front_text(bytes : Bytes, twin : Twin, lo : Int32, b : Int32) : {String, Int32}
          parts = [] of String
          i = b
          joined = hole = false
          while parts.size < FRONT_PARTS
            stop = skip_space_back(bytes, i, lo)
            break if stop <= lo
            if text = template_text(twin, stop, i)
              parts << text
              joined = bytes[stop - 1] != '`'.ord
              hole = joined
              i = joined ? stop : stop - 1
            elsif bytes[stop - 1] == '+'.ord
              joined = true
              i = stop - 1
            elsif joined && (start = operand_start(bytes, lo, stop)) < stop
              chosen = half_of(bytes, twin, lo, start) if hole
              parts << (chosen ? UNKNOWN : operand_text(bytes, twin, start, stop))
              start = chosen if chosen
              joined = false
              i = start
            elsif word = LED_BY.find { |led| word_before?(bytes, lo, stop, led) }
              i = stop - word.size
            else
              break
            end
          end
          {parts.reverse!.join, i}
        end

        # The text of a template in [from, to) that a `${` ends, or nil.
        private def self.template_text(twin : Twin, from : Int32, to : Int32) : String?
          return if to - from < PLACEHOLDER.size
          text = twin.text_at(from, twin.kept_at(to) - twin.kept_at(from)).rstrip
          text.rchop("${").lstrip.lchop('}') if text.ends_with?("${")
        end

        # Where the string, the group, or the name with its calls starts that ends at `stop`.
        private def self.operand_start(bytes : Bytes, lo : Int32, stop : Int32) : Int32
          return string_start(bytes, lo, stop) || stop if bytes[stop - 1].in?('"'.ord, '\''.ord, '`'.ord)
          start = chain_start(bytes, lo, stop)
          start > lo && start < stop && bytes[start] == '.'.ord ? string_start(bytes, lo, start) || start : start
        end

        # Where the string starts that ends at `stop`.
        private def self.string_start(bytes : Bytes, lo : Int32, stop : Int32) : Int32?
          return unless stop - 2 >= lo && bytes[stop - 1].in?('"'.ord, '\''.ord, '`'.ord)
          bytes[lo...stop - 1].rindex(bytes[stop - 1]).try(&.+(lo))
        end

        # Where the placeholder of a template starts that the operand at `start` is only the last half of a choice in:
        # `${c?"":"/app/"}`.
        private def self.half_of(bytes : Bytes, twin : Twin, lo : Int32, start : Int32) : Int32?
          stop = skip_space_back(bytes, start, lo)
          return unless stop > lo && bytes[stop - 1].in?(':'.ord, '|'.ord, '&'.ord) && !template_text(twin, stop, start)
          i = stop
          while (i -= 1) > {stop - CHOICE_WINDOW, lo}.max
            # What the template writes is blank there.
            return i if bytes[i - 1].unsafe_chr.ascii_whitespace? && !bytes[i].unsafe_chr.ascii_whitespace? && template_text(twin, skip_space_back(bytes, i, lo), i)
          end
          start
        end

        CHOICE_WINDOW = 200

        # What the operand at [from, to) puts into the URL: a string as it is, and of a choice
        # (`(s?"https://":"http://")`) what settles the least.
        private def self.operand_text(bytes : Bytes, twin : Twin, from : Int32, to : Int32) : String
          text = twin.text_at(from, twin.kept_at(to) - twin.kept_at(from))
          if bytes[from] == '('.ord && (m = JsScan.two_halves.match(text)) && !masked(m.pre_match).includes?(':')
            least_settled({m[1], m[2]})
          elsif bytes[from].in?('"'.ord, '\''.ord, '`'.ord, '('.ord) || text.includes?(".concat(")
            pieces_of(text)
          else
            JsScan.page_part(text)
          end
        end

        # Of the two a choice ends with, the one that leaves the host open: `(t.startsWith("http")?"":"/app/")+t`. The `&` of
        # `(u.includes("?")?"&":"?")` stands behind a query.
        private def self.least_settled(halves : {String, String}) : String
          halves.find { |half| JsScan.open_host.matches?(half) } ||
            halves.find { |half| !half.starts_with?('&') && !JsScan.settled_front.matches?(half) } ||
            halves.find(halves[1]) { |half| !half.starts_with?('&') }
        end

        class_getter two_halves : Regex { Utf8.tolerant(/\?\s*+(?|"([^"]*+)"|'([^']*+)'|`([^`$]*+)`)\s*+:\s*+(?|"([^"]*+)"|'([^']*+)'|`([^`$]*+)`)\s*+\)\z/) }
        class_getter open_host : Regex { /\A(?:https?:)?[\/\\]{2}[^\/\\?#]*\z/i }

        # `text` with an `s` for each byte of its strings and its patterns.
        private def self.masked(text : String) : String
          text.gsub(JsScan.literal) { |found| "s" * found.bytesize }
        end

        class_getter literal : Regex do
          Utf8.tolerant(/"(?:[^"\\]|\\.)*+"|'(?:[^'\\]|\\.)*+'|`(?:[^`\\]|\\.)*+`|\/(?![*\/])(?:[^\/\\\n\[]|\\.|\[(?:[^\]\\\n]|\\.)*+\])++\/[a-z]*+(?=\s*+\.\s*+(?:test|exec)\b)/)
        end

        # The strings in `text`, with what is known of each name between them. What an argument chooses is not known, and
        # so is nothing behind it: `"/x?u=".concat(c?"a":"b")`.
        private def self.pieces_of(text : String) : String
          return joined_pieces(text) unless text.matches?(JsScan.chooses)
          code = masked(text)
          at = JsScan.chooses.match(code).try(&.byte_begin(0)) || return joined_pieces(text)
          depth = 0
          while at > 0
            case code.byte_at(at - 1)
            when ')'.ord, ']'.ord then depth += 1
            when '('.ord, '['.ord then break if (depth -= 1) < 0
            when ','.ord          then break if depth == 0
            end
            at -= 1
          end
          joined_pieces(text.byte_slice(0, at)) + UNKNOWN
        end

        class_getter chooses : Regex { Utf8.tolerant(/\?(?!\.\D)|\|\||&&/) }

        private def self.joined_pieces(text : String) : String
          String.build do |io|
            text.scan(JsScan.url_piece) do |m|
              if template = m[2]?
                io << template.gsub(JsScan.placeholder) { |_, hole| JsScan.page_part(hole[1]) }
              elsif name = m[3]?
                io << JsScan.page_part(name)
              else
                io << m[1]
              end
            end
          end
        end

        class_getter url_piece : Regex do
          Utf8.tolerant(/(?|"([^"]*+)"|'([^']*+)')|`([^`]*+)`|((?<![\w$.])(?:[\w$]++\??\.(?!concat\b))*+[\w$]++)/)
        end
        class_getter placeholder : Regex { Utf8.tolerant(/\$\{\s*+([^{}]*?)\s*\}/) }

        # What the page's own address has at `path`, as a stand-in.
        def self.page_part(path : String) : String
          case JsScan.own_address.match(path).try(&.[1])
          when nil                then UNKNOWN
          when "protocol"         then "https:"
          when "host", "hostname" then "host"
          when "origin"           then "https://host"
          when "pathname"         then "/path"
          else                         "https://host/path"
          end
        end

        class_getter own_address : Regex { Utf8.tolerant(/\A(?:[\w$]+\??\.)*(?:location\??\.|(?=origin\z))(protocol|hostname|host|origin|pathname|href)\z/) }

        # The bracket that is open around what stands at `i`, and whether a `,` stands between them.
        private def self.bracket_around(bytes : Bytes, lo : Int32, i : Int32) : {Int32, Bool}?
          depth = 0
          later = false
          while (i -= 1) >= lo
            case bytes[i]
            when ')'.ord, ']'.ord then depth += 1
            when '('.ord, '['.ord then return {i, later} if (depth -= 1) < 0
            when ','.ord          then later ||= depth == 0
            end
          end
        end

        # Does what stands in front of the argument at `i`, in the bracket at `open`, settle it: what `concat` joins
        # (`"".concat(a,"/x?u=").concat(t)`), or in front of a `later` one an address to put a value into
        # (`f("/list","page",t)`, `f(location.href,"page",t)`)? Not in `(a,t)`, nor in a list that is not joined (`["/home",t][i]`).
        private def self.settled_before?(bytes : Bytes, twin : Twin, lo : Int32, open : Int32, i : Int32, later : Bool) : Bool
          name = bytes[open] == '('.ord ? call_name(bytes, lo, open) : CONCAT
          if name == CONCAT
            return false if bytes[open] == '['.ord && !joined_list?(bytes, open)
            start = bytes[open] == '('.ord ? operand_start(bytes, lo, open) : open
            return JsScan.settled_front.matches?(pieces_of(twin.text_at(start, twin.kept_at(i) - twin.kept_at(start))))
          end
          return false if name.empty? || !later || (name.in?(REPLACES) && receiver_text(bytes, twin, lo, chain_start(bytes, lo, open)))
          first = twin.text_at(open + 1, OWN_HOST_WINDOW)
          JsScan.own_host.matches?(first) || JsScan.own_url.matches?(first) || JsScan.url_editor.matches?(Utf8.text(name))
        end

        # What they put into a string is judged by the string: `"%s?ok=1".replace("%s",t)`.
        REPLACES = {"replace".to_slice, "replaceAll".to_slice}

        private def self.joined_list?(bytes : Bytes, open : Int32) : Bool
          stop = closed_at(bytes, open, {open + LIST_WINDOW, bytes.size}.min) || return false
          JsScan.list_joined.matches?(Utf8.text(bytes[stop, {12, bytes.size - stop}.min]))
        end

        LIST_WINDOW = 2000
        class_getter list_joined : Regex { Utf8.tolerant(/\A\s*+\??\.\s*+(?:join|concat)\b/) }

        class_getter own_url : Regex { Utf8.tolerant(/\A\s*(?:[\w$]+\??\.)*(?:location\??\.(?:href|pathname)|document\.URL)\s*,/) }

        # The string that a method is called on at `i`, and where it starts: `"/x?q=%s".replace(`. Of one that has a mark
        # for the name (`"%s?ok=1".replace("%s",t)`) what stands in front of it.
        private def self.receiver_text(bytes : Bytes, twin : Twin, lo : Int32, i : Int32) : {Int32, String}?
          return unless bytes[i] == '.'.ord && (start = string_start(bytes, lo, i))
          text = twin.text_at(start + 1, twin.kept_at(i) - twin.kept_at(start) - 2)
          mark = JsScan.mark_replaced.match(twin.text_at(i, 80)).try(&.[1])
          {start, mark ? text.partition(mark)[0] : text}
        end

        class_getter mark_replaced : Regex { Utf8.tolerant(/\A\.\s*+replace(?:All)?\(\s*+(?|"([^"]++)"|'([^']++)')\s*+,/) }
      end
    end
  end
end
