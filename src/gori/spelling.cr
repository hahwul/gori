require "./ascii_bytes"

module Gori
  # How text reaches the wire once an encoder has been at it. A search is typed the way a reader
  # sees the text (`user@example.com`, `<script>`, `검색`), and a form or a URL percent-encodes it,
  # JSON writes `\"`, `\/` and `\u003c`, HTML `&lt;` and `&#39;`. Each method here turns a needle
  # into the pattern that matches all of its spellings, for `SafeRegexp`.
  #
  # An ASCII letter or digit, `-`, `.` and `_` have one spelling. No encoder touches them, so `%61`
  # for `a` is somebody's evasion, and a `~` term can say so.
  module Spelling
    extend self

    def encoded?(char : Char) : Bool
      !(char.ascii_alphanumeric? || char.in?('-', '.', '_'))
    end

    # `value` as a URL or a header carries it: percent-encoded or not, and `+` for a space. nil when
    # it has one spelling.
    def percent(value : String) : String?
      return nil unless value.each_char.any? { |c| encoded?(c) }
      "(?i)" + value.each_char.join { |c| encoded?(c) ? "(?:#{(url_forms(c)).join('|')})" : Regex.escape(c.to_s) }
    end

    # `value` as a body carries it. `form` for one that may be a posted form, where `+` is a space.
    def body(value : String, *, form : Bool = false) : String
      "(?i)" + value.each_char.join do |c|
        next Regex.escape(c.to_s) unless encoded?(c)
        forms = form || c != ' ' ? url_forms(c) : [" ", "%20"]
        "(?:#{(forms + text_forms(c)).join('|')})"
      end
    end

    # Could `text` spell anything another way? Every form above starts with one of these.
    def escapes?(text : Bytes) : Bool
      AsciiBytes.index_any(text, 0, 0x25_u8, 0x26_u8, 0x2B_u8, 0x5C_u8) < text.size
    end

    # The literal whose spellings `body` matches, as a pattern; nil when it has one spelling.
    def typed(value : String) : String?
      "(?i)#{Regex.escape(value)}" if value.each_char.any? { |c| encoded?(c) }
    end

    private def url_forms(c : Char) : Array(String)
      forms = [Regex.escape(c.to_s)]
      forms << "\\+" if c == ' '
      forms.concat(cases(c).map { |k| k.to_s.bytes.join { |byte| "%%%02X" % byte } })
    end

    # JSON inside a JSON string doubles its backslashes, so a few may stand before an escape.
    # Counted, not `*`: a body made of backslashes would cost its length squared.
    private SLASHES = "\\\\{1,8}"

    private def text_forms(c : Char) : Array(String)
      return [] of String if c == ' '
      forms = cases(c).flat_map do |k|
        [k.to_s.to_utf16.join { |unit| "#{SLASHES}u%04x" % unit }, "&#(?:0{0,3}#{k.ord}|x0{0,4}#{k.ord.to_s(16)});"]
      end
      forms << "#{SLASHES}#{Regex.escape(c.to_s)}" if BACKSLASHED.includes?(c)
      forms << "\\\\{2,8}" if c == '\\'
      ENTITIES.each { |name, char| forms << "&#{name};" if char == c }
      forms
    end

    # `(?i)` folds a character, and not what its bytes or code unit are written as.
    private def cases(c : Char) : Array(Char)
      c.ascii? ? [c] : [c, c.downcase, c.upcase].uniq!
    end

    BACKSLASHED = {'"', '\'', '/'}
    ENTITIES    = {"amp" => '&', "lt" => '<', "gt" => '>', "quot" => '"', "apos" => '\''}
  end
end
