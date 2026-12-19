require "./diff"

module Gori
  module Repeater
    # INTRA-line diff: which parts of a changed line actually changed.
    #
    # A line diff can only say "this line is different", so the Comparer painted a whole
    # changed row red on the left and green on the right. For the comparisons this tab is
    # actually used for — the same response with one flipped field, a re-signed token, a
    # different `id` in a JSON object — that is the entire line lit up to report a
    # ten-character difference, and finding the difference was left to the operator's eyes.
    #
    # The unit is a TOKEN, not a character: a run of word characters, or a run of anything
    # else. Character-level LCS on a minified body produces a shredded highlight (every
    # brace and quote its own island); tokens keep `"user"` → `"admin"` as one legible
    # change and keep the table small enough to run on every visible row of every frame.
    module WordDiff
      # Past this many tokens on either side the intra-line highlight is dropped and the
      # caller falls back to the whole-line one. The DP is O(m*n) and this runs per VISIBLE
      # row, so the ceiling is what keeps a minified multi-KB line from costing a frame.
      # A line with 400+ tokens has no legible "the changed part" to point at anyway.
      MAX_TOKENS = 400

      # One run of a line, flagged with whether it differs from the other side.
      record Piece, text : String, changed : Bool

      # `a` (left/old) and `b` (right/new) split into pieces, each side complete: the
      # concatenation of a side's piece texts is exactly the line it came from, so a caller
      # can style the pieces and lose nothing.
      def self.pieces(a : String, b : String) : {Array(Piece), Array(Piece)}
        return {[Piece.new(a, false)], [Piece.new(b, false)]} if a == b
        return whole(a, b) if a.empty? || b.empty?
        at = tokenize(a, MAX_TOKENS)
        return whole(a, b) unless at
        bt = tokenize(b, MAX_TOKENS)
        return whole(a, b) unless bt

        # A token is a line to the same LCS. MAX_TOKENS is below the
        # line cap, so neither input can be truncated.
        diff = Diff.lines(at, bt)
        {merge(a, diff, DiffKind::Add), merge(b, diff, DiffKind::Del)}
      end

      # The fallback: nothing usable to point at inside the line, so each side is one changed
      # run — exactly what a changed row rendered before this module existed.
      private def self.whole(a : String, b : String) : {Array(Piece), Array(Piece)}
        {[Piece.new(a, true)], [Piece.new(b, true)]}
      end

      # Only ASCII letters, digits and underscore are word bytes. Every byte
      # of a multibyte character is in the other class, so transitions are
      # always UTF-8 boundaries. A transition starts a new token even when
      # its run extends for megabytes. Stop before scanning that run.
      private def self.tokenize(s : String, limit : Int32) : Array(String)?
        tokens = [] of String
        start = 0
        word = word_byte?(s.byte_at(0))
        s.to_slice.each_with_index do |byte, i|
          next if word_byte?(byte) == word
          return nil if tokens.size + 1 >= limit
          tokens << s.byte_slice(start, i - start)
          start = i
          word = !word
        end
        tokens << (start == 0 ? s : s.byte_slice(start))
      end

      private def self.word_byte?(byte : UInt8) : Bool
        byte.chr.ascii_alphanumeric? || byte == '_'.ord
      end

      # The edits for one side partition the original bytes. Slice only
      # at a change of style and reuse the input for a single run.
      private def self.merge(text : String, diff : Array(DiffLine), skip : DiffKind) : Array(Piece)
        pieces = [] of Piece
        start = offset = 0
        changed = false
        diff.each do |item|
          next if item.kind == skip
          different = !item.kind.same?
          if changed != different
            pieces << Piece.new(text.byte_slice(start, offset - start), changed) if offset > start
            start = offset
            changed = different
          end
          offset += item.text.bytesize
        end
        pieces << Piece.new(start == 0 ? text : text.byte_slice(start), changed)
      end
    end
  end
end
