require "./cell_style"

module Gori::Tui
  # Parses one line of terminal output containing ANSI/SGR escape sequences into
  # styled Segments the Screen can draw. Only SGR (colour/attribute) sequences are
  # interpreted; every other escape (cursor moves, erases, OSC title sets, …) is
  # consumed and dropped so it can't corrupt the cell grid. The parser NEVER raises:
  # a malformed or truncated sequence degrades to the plain text with escapes stripped.
  #
  # `fg`/`bg` are nil when the sequence selects the terminal default (SGR 39/49, or
  # a reset) — the renderer substitutes the theme's own colours, keeping this parser
  # theme-agnostic. Used by the statusline to colour a user script's stdout.
  module Ansi
    record Segment, text : String, fg : Color?, bg : Color?, attr : Attribute

    ESC = '\e'

    # Split `line` into styled runs. `line` is expected to be a single row already
    # (the statusline keeps only the first line of a command's output).
    def self.parse(line : String) : Array(Segment)
      return [] of Segment if line.empty?
      begin
        # ESC and the CSI parameters are ASCII. Copy runs directly, keeping
        # the replacement characters that the old character walk produced.
        line = line.scrub unless line.valid_encoding?
        return [Segment.new(line, nil, nil, Attribute::None)] unless line.includes?(ESC)
        segments = [] of Segment
        bytes = line.to_slice
        n = bytes.size
        buf = nil.as(String::Builder?)
        run = Bytes.empty
        fg = nil.as(Color?)
        bg = nil.as(Color?)
        attr = Attribute::None
        i = 0
        while i < n
          esc = bytes.index(0x1b_u8, i) || n
          if esc > i
            unless run.empty?
              (buf ||= String::Builder.new).write(run)
            end
            run = bytes[i, esc - i]
          end
          break if esc >= n - 1
          i = esc + 1
          case bytes[i]
          when 0x5b # CSI
            i += 1
            start = i
            while i < n && 0x30 <= bytes[i] <= 0x3F
              i += 1
            end
            stop = i
            while i < n && 0x20 <= bytes[i] <= 0x2F
              i += 1
            end
            break if i == n
            if bytes[i] == 'm'.ord
              unless run.empty?
                segments << Segment.new(finish_run(buf, run), fg, bg, attr)
                buf = nil
                run = Bytes.empty
              end
              fg, bg, attr = apply_sgr(bytes[start, stop - start], fg, bg, attr)
            end
            # Even a malformed final consumes one whole character.
            i += Char::Reader.new(line, i).current_char_width
          when 0x5d # OSC, through BEL or ST
            i = osc_end(bytes, i + 1)
          else
            i += Char::Reader.new(line, i).current_char_width
          end
        end
        segments << Segment.new(finish_run(buf, run), fg, bg, attr) unless run.empty?
        segments
      rescue
        # Paranoia backstop: never let a render frame crash on odd input.
        [Segment.new(strip(line), nil, nil, Attribute::None)]
      end
    end

    # Most spans are contiguous. Only stripped controls between two
    # pieces of the same span need a builder.
    private def self.finish_run(buf, tail) : String
      return String.new(tail) unless buf
      buf.write(tail)
      buf.to_s
    end

    private def self.osc_end(bytes : Bytes, i : Int32) : Int32
      # Skip long title spans in fixed windows. Stop at the first
      # possible terminator and resolve BEL or ST, even across a window.
      while bytes.size - i >= 256
        chunk = bytes[i, 256]
        break if chunk.index(0x1b_u8) || chunk.index(0x07_u8)
        i += 256
      end
      while i < bytes.size
        return i + 1 if bytes[i] == 0x07
        return i + 2 if bytes[i] == 0x1b && bytes[i + 1]? == '\\'.ord
        i += 1
      end
      i
    end

    # Apply one SGR sequence's parameters to the running style, returning the updated
    # {fg, bg, attr}. Unknown codes are ignored; a malformed extended-colour tail stops
    # consuming further params rather than reading past the end.
    private def self.apply_sgr(params : Bytes, fg : Color?, bg : Color?,
                               attr : Attribute) : {Color?, Color?, Attribute}
      # An empty parameter list (bare ESC[m) means reset.
      return {nil, nil, Attribute::None} if params.empty?
      # ITU T.416 spells extended colour with `:` sub-parameters — `38:2::r:g:b`, `38:5:n`,
      # and `4:3` for a curly underline — where one `;`-parameter carries its own arguments.
      # Splitting on `;` alone leaves that whole group as a single non-numeric string, and
      # `to_i? || 0` then read it as code 0: a truecolor sequence written the ITU way
      # SILENTLY RESET the style instead of setting a colour. Handled before the loop, so
      # the `;` reader below stays the plain-integer reader it has always been.
      return apply_sgr_subparams(params, fg, bg, attr) if params.includes?(':'.ord)
      # A parameter that is not an integer at all is malformed, and ignoring one is always
      # safer than obeying it: `0` here is the RESET code, so a typo would wipe the style.
      unless params.includes?(';'.ord)
        return {fg, bg, attr} unless code = number(params)
        return apply_codes(StaticArray[code], fg, bg, attr)
      end
      # Eight slots cover bold plus a truecolour and two attributes.
      # An unusual longer run can still use the complete parameter list.
      local = uninitialized Int32[8]
      count = 0
      overflow = nil.as(Array(Int32)?)
      start = 0
      loop do
        stop = params.index(';'.ord.to_u8, start) || params.size
        if code = number(params[start...stop])
          if count < local.size
            local[count] = code
            count += 1
          else
            (overflow ||= local.to_a) << code
          end
        end
        break if stop == params.size
        start = stop + 1
      end
      apply_codes(overflow || local.to_slice[0, count], fg, bg, attr)
    end

    # CSI fields contain only bytes 0x30..0x3f. Empty fields mean
    # reset, while private markers and overflowing integers are ignored.
    private def self.number(bytes : Bytes) : Int32?
      value = 0
      bytes.each do |byte|
        digit = byte.to_i - '0'.ord
        return nil unless 0 <= digit <= 9
        return nil if value > (Int32::MAX - digit) // 10
        value = value * 10 + digit
      end
      value
    end

    private def self.apply_codes(codes, fg, bg, attr)
      i = 0
      while i < codes.size
        code = codes[i]
        case code
        when 0        then fg = nil; bg = nil; attr = Attribute::None
        when 1        then attr |= Attribute::Bold
        when 2        then attr |= Attribute::Dim
        when 3        then attr |= Attribute::Cursive
        when 4        then attr |= Attribute::Underline
        when 5        then attr |= Attribute::Blink
        when 7        then attr |= Attribute::Reverse
        when 8        then attr |= Attribute::Hidden
        when 9        then attr |= Attribute::Strikethrough
        when 22       then attr &= ~(Attribute::Bold | Attribute::Dim)
        when 23       then attr &= ~Attribute::Cursive
        when 24       then attr &= ~Attribute::Underline
        when 25       then attr &= ~Attribute::Blink
        when 27       then attr &= ~Attribute::Reverse
        when 28       then attr &= ~Attribute::Hidden
        when 29       then attr &= ~Attribute::Strikethrough
        when 30..37   then fg = Color.ansi8(code - 30)
        when 39       then fg = nil
        when 40..47   then bg = Color.ansi8(code - 40)
        when 49       then bg = nil
        when 90..97   then fg = Color.ansi256(code - 90 + 8)
        when 100..107 then bg = Color.ansi256(code - 100 + 8)
        when 38, 48
          # Extended colour: 38;5;n (256) or 38;2;r;g;b (truecolor); 48 = background.
          is_fg = code == 38
          break unless i + 1 < codes.size
          mode = codes[i + 1]
          if mode == 5 && i + 2 < codes.size
            col = Color.ansi256(clamp255(codes[i + 2]))
            is_fg ? (fg = col) : (bg = col)
            i += 2
          elsif mode == 2 && i + 4 < codes.size
            col = Color.rgb(clamp255(codes[i + 2]), clamp255(codes[i + 3]), clamp255(codes[i + 4]))
            is_fg ? (fg = col) : (bg = col)
            i += 4
          else
            # malformed / short tail — stop so we never read past the params
            break
          end
        else
          # unsupported SGR code — ignore
        end
        i += 1
      end
      {fg, bg, attr}
    end

    # One SGR sequence whose parameters carry `:` sub-parameters (ITU T.416), where a single
    # `;`-parameter carries its own arguments — `38:2::r:g:b`, `38:5:n`, `4:3` (curly
    # underline). Each colon group is read as a unit; the plain groups around it are gathered
    # into RUNS and handed back to the `;` reader intact, because a sequence may mix the two
    # (`4:3;38;5;196`) and `38;5;196` only means a colour while its three parameters are read
    # together — split apart, the `5` would be Blink.
    private def self.apply_sgr_subparams(params : Bytes, fg : Color?, bg : Color?,
                                         attr : Attribute) : {Color?, Color?, Attribute}
      start = run = 0
      loop do
        stop = params.index(';'.ord.to_u8, start) || params.size
        group = params[start...stop]
        if group.includes?(':'.ord)
          if start > run
            fg, bg, attr = apply_sgr(params[run, start - run - 1], fg, bg, attr)
          end
          fg, bg, attr = apply_subparam_group(group, fg, bg, attr)
          run = stop + 1
        end
        break if stop == params.size
        start = stop + 1
      end
      run > params.size ? {fg, bg, attr} : apply_sgr(params[run..], fg, bg, attr)
    end

    # One `:`-joined parameter group. An extended-colour group sets the colour from its own
    # arguments; anything else applies its LEADING code (so `4:3` still underlines) and drops
    # the styling detail gori has no cell for.
    private def self.apply_subparam_group(group : Bytes, fg : Color?, bg : Color?,
                                          attr : Attribute) : {Color?, Color?, Attribute}
      # Only the first six fields can affect the result. An empty
      # leading code is a reset, but missing colour channels stay nil.
      sub = StaticArray(Int32?, 6).new(nil)
      count = start = 0
      while count < sub.size
        stop = group.index(':'.ord.to_u8, start) || group.size
        sub[count] = number(group[start...stop]) if stop > start || count.zero?
        count += 1
        break if stop == group.size
        start = stop + 1
      end
      return {fg, bg, attr} unless code = sub[0]
      if code == 38 || code == 48
        # nil ⇒ the group carried no readable colour; leave the running style ALONE rather
        # than guess, which is the whole point of handling this form separately.
        if col = subparam_color(sub, count)
          code == 38 ? (fg = col) : (bg = col)
        end
        {fg, bg, attr}
      else
        apply_codes(StaticArray[code], fg, bg, attr)
      end
    end

    # The colour a `38:…` / `48:…` sub-parameter group carries, or nil when it carries none.
    private def self.subparam_color(sub, count) : Color?
      case sub[1]
      when 5 then sub[2].try { |n| Color.ansi256(clamp255(n)) }
      when 2 then truecolor_subparam(sub, count)
      end
    end

    # `38:2` in its two live spellings. T.416 writes [2, colour-space, r, g, b] and may append
    # tolerance parameters after the blue; several emitters drop the colour-space slot entirely
    # and write [2, r, g, b]. Counted FROM THE LEFT on an explicit arity switch, because the
    # obvious shortcut — take the last three — reads `38:2::255:0:0:1` (red, plus a tolerance)
    # as rgb(0, 0, 1), a confident black. Fewer than four arguments carries no colour at all:
    # `38:2:1:2` would otherwise read its own mode digit as red.
    private def self.truecolor_subparam(sub, count) : Color?
      return if count < 5
      start = count == 5 ? 2 : 3
      return unless r = sub[start]
      return unless g = sub[start + 1]
      return unless b = sub[start + 2]
      Color.rgb(clamp255(r), clamp255(g), clamp255(b))
    end

    private def self.clamp255(v : Int32) : Int32
      v < 0 ? 0 : (v > 255 ? 255 : v)
    end

    # Crude escape-stripper used only by the rescue backstop: drop ESC and everything
    # up to and including the next ASCII letter.
    private def self.strip(line : String) : String
      String.build do |sb|
        chars = line.chars
        i = 0
        while i < chars.size
          if chars[i] == ESC
            i += 1
            while i < chars.size && !chars[i].ascii_letter?
              i += 1
            end
            i += 1 if i < chars.size
          else
            sb << chars[i]
            i += 1
          end
        end
      end
    end
  end
end
