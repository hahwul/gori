require "./ascii_bytes"

module Gori
  # How text reaches the wire once an encoder has been at it. A search is typed the way a reader
  # sees the text (`user@example.com`, `<script>`, `검색`), and a form or a URL percent-encodes it,
  # JSON writes `\"`, `\/` and `\u003c`, HTML `&lt;` and `&#39;`. Each method here turns a needle
  # into the pattern that matches all of its spellings, for `SafeRegexp`.
  #
  # An ASCII letter or digit, `-`, `.` and `_` have one spelling. No encoder touches them, so `%61`
  # for `a` is somebody's evasion, and a `~` term can say so.
  #
  # nil from `percent` and `body` is a value with nothing but itself to match: it has one spelling,
  # or its pattern is more than PCRE2 compiles. Text that holds the value as typed is a match
  # whatever the pattern says, and cheaper to look for, so a caller tries `literal` first.
  module Spelling
    extend self

    # PCRE2 refuses a pattern that compiles to more than 64 KiB, which a kilobyte of pasted JSON or
    # Korean reaches. None with a source this long compiles to less.
    private SOURCE_MAX = 128 * 1024

    def encoded?(char : Char) : Bool
      !(char.ascii_alphanumeric? || char.in?('-', '.', '_'))
    end

    # `value` as typed, in any case.
    def literal(value : String) : String
      "(?i)#{Regex.escape(value)}"
    end

    # `value` as a URL or a header carries it: percent-encoded or not, and `+` for a space.
    def percent(value : String) : String?
      return nil unless value.each_char.any? { |c| encoded?(c) }
      build(value) { |io, c| encoded?(c) ? any(io, url_forms(c, plus: true)) : io << Regex.escape(c.to_s) }
    end

    # `value` as a body carries it. `form` for a posted form, where `+` is a space. A long value
    # goes without its HTML entities, the largest of the forms, before it goes without them all.
    def body(value : String, *, form : Bool = false) : String?
      return nil unless value.each_char.any? { |c| encoded?(c) }
      body_pattern(value, form, html: true) || body_pattern(value, form, html: false)
    end

    private def body_pattern(value : String, form : Bool, html : Bool) : String?
      chars = value.chars
      at = slashes = 0
      build(value) do |io, c|
        at += 1
        if c == '\\'
          slashes += 1
          next if chars[at]? == '\\'
          backslashes(io, slashes)
        elsif encoded?(c)
          any(io, url_forms(c, form) + text_forms(c, slashes > 0, html))
        else
          io << Regex.escape(c.to_s)
        end
        slashes = 0 unless c == '\\'
      end
    end

    # Could `text` spell anything another way? Every form here starts with one of these.
    def escapes?(text : Bytes) : Bool
      AsciiBytes.index_any(text, 0, 0x25_u8, 0x26_u8, 0x2B_u8, 0x5C_u8) < text.size
    end

    # The pattern of one character after another, or nil when it is too large. What a source
    # compiles to is PCRE2's to say: a counted group is copied out, a letter can have three cases.
    # Asked with the callout `SafeRegexp.budgeted` adds, which takes room too.
    private def build(value : String, & : String::Builder, Char ->) : String?
      pattern = String.build do |io|
        io << "(?i)"
        value.each_char do |c|
          yield io, c
          return nil if io.bytesize > SOURCE_MAX
        end
      end
      pattern unless Regex.error?("(?C)#{pattern}")
    end

    private def any(io : IO, forms : Array(String)) : Nil
      io << "(?:"
      forms.join(io, '|')
      io << ')'
    end

    private def url_forms(c : Char, plus : Bool) : Array(String)
      forms = [Regex.escape(c.to_s)]
      forms << "\\+" if c == ' ' && plus
      forms.concat(cases(c).map { |k| k.to_s.bytes.join { |byte| "%%%02X" % byte } })
    end

    # The backslashes before an escape: JSON inside a JSON string doubles them, so any number, and
    # all there are. From the first one only, or a body made of backslashes would cost its length
    # squared.
    private SLASHES = "(?<!\\\\)\\\\++"

    # `after`: the needle has backslashes before `c`, and `backslashes` took those of its escape,
    # unless it read its own as `\u005c`.
    private def text_forms(c : Char, after : Bool, html : Bool) : Array(String)
      return [] of String if c == ' '
      units = cases(c).map(&.to_s.to_utf16.join("\\\\++") { |unit| "u%04x" % unit })
      forms = ["#{after ? "(?:(?<=\\\\)|#{SLASHES})" : SLASHES}(?:#{units.join('|')}#{"|" + Regex.escape(c.to_s) if BACKSLASHED.includes?(c)})"]
      forms << entity(c) if html
      forms
    end

    # `n` backslashes in a row, which is one thing to match and not `n`: each of them could be any
    # number, and there are more ways to share out a long run than there is time to try. Past five
    # levels of JSON in JSON (31) it is looked for as backslashes alone.
    private def backslashes(io : IO, n : Int32) : Nil
      io << "(?:(?<!\\\\)\\\\{" << Math.min(n, 1000) << ",}+"
      io << "|(?:%5C|" << SLASHES << "u005c|" << entity('\\') << "){" << n << '}' if n <= 32
      io << ')'
    end

    private def entity(c : Char) : String
      numbers = cases(c).join('|') { |k| "0{0,3}#{k.ord}|x0{0,4}#{k.ord.to_s(16)}" }
      name = ENTITIES.find { |_, char| char == c }.try { |known, _| "|#{known}" }
      "&(?:#(?:#{numbers})#{name});"
    end

    # `(?i)` folds a character, and not what its bytes or code unit are written as. A letter whose
    # other case is ASCII (`ı`) has no second form: nothing encodes that one.
    private def cases(c : Char) : Array(Char)
      c.ascii? ? [c] : [c, c.downcase, c.upcase].uniq!.reject!(&.ascii?)
    end

    BACKSLASHED = {'"', '\'', '/'}
    ENTITIES    = {"amp" => '&', "lt" => '<', "gt" => '>', "quot" => '"', "apos" => '\''}
  end
end
