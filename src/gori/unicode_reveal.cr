require "termisu"
require "./ascii_bytes"

module Gori::UnicodeReveal
  # Codepoints that may draw as one glyph; `⟨…⟩` stands for the rest. A letter with a million
  # accents is one grapheme, and all 2 MiB of it went into one cell on every frame. The longest
  # emoji sequence has 10.
  GLYPH_MAX = 64

  OVERFLOW_MARKER = "⟨…⟩"

  # Codepoints of one grapheme worth classifying for the screen. Badges are 3 columns or more, so
  # what comes after these is past the edge of any terminal, and a grapheme is never scrolled into.
  SCREEN_MAX = 4096

  C0_NAMES = %w[
    NUL SOH STX ETX EOT ENQ ACK BEL BS TAB LF VT FF CR SO SI
    DLE DC1 DC2 DC3 DC4 NAK SYN ETB CAN EM SUB ESC FS GS RS US
  ]

  SPACE_NAMES = {
    0x00a0 => "NBSP",
    0x1680 => "OGHAM SPACE",
    0x2000 => "EN QUAD",
    0x2001 => "EM QUAD",
    0x2002 => "EN SPACE",
    0x2003 => "EM SPACE",
    0x2004 => "THREE-PER-EM SPACE",
    0x2005 => "FOUR-PER-EM SPACE",
    0x2006 => "SIX-PER-EM SPACE",
    0x2007 => "FIGURE SPACE",
    0x2008 => "PUNCTUATION SPACE",
    0x2009 => "THIN SPACE",
    0x200a => "HAIR SPACE",
    0x202f => "NNBSP",
    0x205f => "MMSP",
    0x3000 => "IDEOGRAPHIC SPACE",
  }

  # A codepoint's visible name. Cf characters and standalone zero-width codepoints are named
  # even when the terminal would otherwise combine them with a neighbour. The caller decides
  # whether to display a badge or keep the codepoint in its wire representation.
  def self.label(codepoint : Int32) : String?
    label(codepoint, nil)
  end

  # Width measurement also needs the same zero-width verdict as label.
  def self.label_and_width(ch : Char) : {String?, Int32}
    width = Termisu::UnicodeWidth.codepoint_width(ch.ord)
    {label(ch.ord, width), width.to_i32}
  end

  private def self.label(codepoint : Int32, width : UInt8?) : String?
    return nil if codepoint < 0 || codepoint > 0x10ffff
    return C0_NAMES[codepoint]? if codepoint < 0x20
    return nil if codepoint < 0x7f # Every printable ASCII cell reaches this from Screen#cell.
    return "DEL" if codepoint == 0x7f
    return "TAG #{(codepoint - 0xe0000).unsafe_chr}" if (0xe0020..0xe007e).includes?(codepoint)

    # Supplementary planes below the tags and variation selectors have
    # no named spaces or format labels here. Standalone zero-width marks
    # still take the usual fallback.
    return fallback_label(codepoint, width) if 0x10000 <= codepoint < 0xe0000

    named_label(codepoint) || fallback_label(codepoint, width)
  end

  private def self.named_label(codepoint : Int32) : String?
    format_label(codepoint) || bidi_label(codepoint) || special_label(codepoint) ||
      variation_label(codepoint) || SPACE_NAMES[codepoint]?
  end

  private def self.format_label(codepoint : Int32) : String?
    case codepoint
    when 0x00ad then "SHY"
    when 0x034f then "CGJ"
    when 0x061c then "ALM"
    when 0x180e then "MVS"
    when 0x200b then "ZWSP"
    when 0x200c then "ZWNJ"
    when 0x200d then "ZWJ"
    when 0x200e then "LRM"
    when 0x200f then "RLM"
    end
  end

  private def self.bidi_label(codepoint : Int32) : String?
    case codepoint
    when 0x202a then "LRE"
    when 0x202b then "RLE"
    when 0x202c then "PDF"
    when 0x202d then "LRO"
    when 0x202e then "RLO"
    when 0x2066 then "LRI"
    when 0x2067 then "RLI"
    when 0x2068 then "FSI"
    when 0x2069 then "PDI"
    end
  end

  private def self.special_label(codepoint : Int32) : String?
    case codepoint
    when  0x2060 then "WJ"
    when  0x2061 then "FUNCTION APPLY"
    when  0x2062 then "INVISIBLE TIMES"
    when  0x2063 then "INVISIBLE SEPARATOR"
    when  0x2064 then "INVISIBLE PLUS"
    when  0xfeff then "BOM"
    when 0xe0001 then "LANGUAGE TAG"
    when 0xe007f then "CANCEL TAG"
    end
  end

  # The common emoji presentation selectors are usually kept attached.
  # Do not build a temporary name on every occurrence.
  private VARIATION_NAMES = %w[VS1 VS2 VS3 VS4 VS5 VS6 VS7 VS8 VS9 VS10 VS11 VS12 VS13 VS14 VS15 VS16]

  private def self.variation_label(codepoint : Int32) : String?
    if (0xfe00..0xfe0f).includes?(codepoint)
      VARIATION_NAMES[codepoint - 0xfe00]
    elsif (0xe0100..0xe01ef).includes?(codepoint)
      "VS#{codepoint - 0xe0100 + 17}"
    end
  end

  private def self.fallback_label(codepoint : Int32, width : UInt8?) : String?
    char = codepoint.unsafe_chr
    return unless char.control? || (width || Termisu::UnicodeWidth.codepoint_width(codepoint)) == 0
    "U+#{codepoint.to_s(16).upcase.rjust(4, '0')}"
  end

  # A display-only replacement for unsafe codepoints in a grapheme. nil is the allocation-free
  # common path. Wire bytes and search text stay untouched; callers that draw it use this result.
  def self.visible(text : String) : String?
    # Most screen cells and terminal strings are printable ASCII. Avoid a builder (and a grapheme
    # walk) for that common case; captured controls still fall through to the classifier below.
    bytes = text.to_slice
    return nil if AsciiBytes.printable?(bytes)
    return ascii_visible(text, multiline: false) if bytes.size > 1 && AsciiBytes.ascii_only?(bytes)

    offset = 0
    output = nil.as(String::Builder?)
    text.each_grapheme do |glyph|
      if io = output
        append_cluster(io, text, offset, glyph)
      elsif needs_badge?(text, offset, glyph)
        # Copy the unmodified prefix once. On malformed input the decoded
        # prefix can differ from its bytes, so render from the beginning.
        return render_all(text) if offset > 0 && !text.valid_encoding?
        # Leave room for the first label. A long cluster may be capped
        # at GLYPH_MAX characters even if the input has megabytes of marks.
        reserve = glyph.size > GLYPH_MAX ? GLYPH_MAX * 4 : 64 * 1024
        output = String::Builder.new(Math.min(text.bytesize, reserve) + 16)
        output.write(bytes[0, offset])
        append_cluster(output, text, offset, glyph)
      end
      offset += glyph.bytesize
    end
    output.try(&.to_s)
  end

  private def self.render_all(text : String) : String
    String.build do |io|
      text.each_grapheme { |g| append_glyph(io, g.to_s) }
    end
  end

  # Crystal keeps individual scalars inline in String::Grapheme. Calling
  # to_s for every one would allocate even on a line with no replacements.
  # A malformed cluster can have the byte size of a replacement character,
  # so only read a complete, valid scalar directly from the source.
  private def self.scalar(text : String, offset : Int32, glyph : String::Grapheme) : Char?
    return unless glyph.size == 1
    byte = text.byte_at(offset)
    return byte.chr if byte < 0x80
    reader = Char::Reader.new(text, offset)
    reader.current_char if reader.current_char_width == glyph.bytesize && reader.error.nil?
  end

  private def self.needs_badge?(text : String, offset : Int32, glyph : String::Grapheme) : Bool
    if ch = scalar(text, offset, glyph)
      !label(ch.ord).nil?
    else
      glyph.size > GLYPH_MAX || badged?(glyph.to_s)
    end
  end

  private def self.append_cluster(io : String::Builder, text : String, offset : Int32, glyph : String::Grapheme) : Nil
    if ch = scalar(text, offset, glyph)
      if name = label(ch.ord)
        io << '⟨' << name << '⟩'
      else
        io << ch
      end
    else
      append_glyph(io, glyph.to_s)
    end
  end

  # ASCII has just one compound grapheme, CRLF. Copy printable runs in
  # bulk. A line-oriented display preserves LF and normalizes CRLF.
  def self.ascii_visible(text : String, *, multiline : Bool) : String?
    bytes = text.to_slice
    start = 0
    io = nil.as(String::Builder?)
    bytes.each_with_index do |b, i|
      next if b >= 0x20 && b < 0x7f
      next if multiline && b == 0x0a
      io ||= String::Builder.new(bytes.size)
      io.write(bytes[start, i - start])
      unless multiline && b == 0x0d && bytes[i + 1]? == 0x0a
        io << '⟨' << label(b.to_i) << '⟩'
      end
      start = i + 1
    end
    return unless io
    io.write(bytes[start..])
    io.to_s
  end

  # The multi-line CLI has already split out line breaks. Emit directly
  # into its builder without segmenting each glyph a second time.
  def self.append_glyph(io : String::Builder, grapheme : String) : Nil
    append_glyph(io, grapheme, Termisu::UnicodeWidth.grapheme_width(grapheme))
  end

  private def self.append_glyph(io : String::Builder, grapheme : String, width : UInt8) : Nil
    run = 0
    each_verdict(grapheme, width) do |char, badge|
      if badge
        io << '⟨' << badge << '⟩'
        run = 0
      elsif (run += 1) <= GLYPH_MAX
        io << char
      elsif run == GLYPH_MAX + 1
        io << OVERFLOW_MARKER
      end
    end
  end

  # The caller has already segmented one grapheme. Preserve the same
  # length cap and contextual labels without finding its boundaries again.
  def self.measure_glyph(grapheme : String, chars : Int32) : {String?, Int32}
    width = Termisu::UnicodeWidth.grapheme_width(grapheme)
    return {nil, width.to_i32} if chars == 2 && width > 0 && emoji_pair?(grapheme)
    visible = if chars > GLYPH_MAX || badged?(grapheme, width)
                # Most two-scalar clusters show one short name.
                # The builder can still grow if both codepoints
                # need long labels.
                String.build(chars == 2 ? 32 : 64) { |io| append_glyph(io, grapheme, width) }
              end
    {visible, width.to_i32}
  end

  # With exactly two scalars there is no keycap or joiner sequence.
  # Only an unlabelled emoji base can keep its presentation selector.
  private def self.emoji_pair?(grapheme : String) : Bool
    reader = Char::Reader.new(grapheme)
    cp = reader.current_char.ord
    mark = reader.next_char.ord
    return false unless mark == 0xfe0e || mark == 0xfe0f
    unlabelled_emoji?(cp)
  end

  private def self.unlabelled_emoji?(cp : Int32) : Bool
    emoji_base?(cp) && label(cp).nil?
  end

  private def self.badged?(grapheme : String, width = Termisu::UnicodeWidth.grapheme_width(grapheme)) : Bool
    each_verdict(grapheme, width) { |_, badge| return true if badge }
    false
  end

  # Yields each codepoint of one grapheme with the name it is drawn as, or nil when it draws as
  # itself. Combining marks and emoji shaping controls stay attached to visible text: their
  # grapheme still renders, so replacing the control would break the glyph.
  #
  # Both passes of `visible` read this one verdict. The whole-grapheme facts it needs are
  # computed at most once per grapheme, and only once a named codepoint asks: recomputing them
  # per codepoint made one long cluster (an emoji ZWJ chain, `a` + ZWJ×n, or a base followed by
  # (SpacingMark VS16)×n, each a single grapheme under UAX #29) quadratic to classify.
  private def self.each_verdict(grapheme : String, width : UInt8, &) : Nil
    # A zero-width mark attached to a visible base keeps its shape.
    # Use the cluster's positive width for the fallback so we never have
    # to build a U+ label just to discard it. Named controls still win.
    attached = width if width > 0
    cluster = nil.as(Cluster?)
    prev = nil.as(Char?)
    grapheme.each_char do |char|
      name = label(char.ord, attached)
      if name && width > 0
        name = nil if contextual_invisible?(char, prev) { cluster ||= cluster_of(grapheme) }
      end
      yield char, name
      prev = char
    end
  end

  # The facts about a whole grapheme that its controls' verdicts depend on: whether it holds two
  # or more emoji bases, and whether it is a keycap sequence (U+20E3 plus a 0-9/#/* base).
  private record Cluster, emoji : Bool, keycap : Bool

  private def self.cluster_of(grapheme : String) : Cluster
    bases = 0
    keycap = false
    keycap_base = false
    grapheme.each_char do |char|
      bases += 1 if bases < 2 && emoji_base?(char.ord)
      keycap = true if char.ord == 0x20e3
      keycap_base = true if keycap_base?(char)
    end
    Cluster.new(bases >= 2, keycap && keycap_base)
  end

  # Only a joiner or a keycap needs information about the entire glyph.
  # VS15/VS16 must follow their base directly. A repeated selector has
  # a named predecessor, so it stays visible along with other selectors.
  private def self.contextual_invisible?(char : Char, prev : Char?, & : -> Cluster) : Bool
    cp = char.ord
    return yield.emoji if cp == 0x200d
    return false unless (cp == 0xfe0e || cp == 0xfe0f) && prev
    return yield.keycap if keycap_base?(prev)
    unlabelled_emoji?(prev.ord)
  end

  private def self.keycap_base?(char : Char) : Bool
    (char >= '0' && char <= '9') || char == '#' || char == '*'
  end

  # Emoji=Yes bases, the BMP text-default ones included (©, ™, ↔, ▶, ⬆, ⭐, 〰, ㊗…), so their
  # VS16 stays attached rather than drawing `▶⟨VS16⟩`.
  private def self.emoji_base?(codepoint : Int32) : Bool
    case codepoint
    when 0x00a9, 0x00ae, 0x203c, 0x2049, 0x2122, 0x2139, 0x24c2, 0x3030, 0x303d, 0x3297, 0x3299,
         0x2194..0x2199, 0x21a9..0x21aa, 0x2300..0x23ff, 0x25aa..0x25ab, 0x25b6, 0x25c0,
         0x25fb..0x25fe, 0x2600..0x27ff, 0x2934..0x2935, 0x2b05..0x2b07, 0x2b1b..0x2b1c, 0x2b50,
         0x2b55, 0x1f000..0x1faff
      true
    else
      false
    end
  end
end
