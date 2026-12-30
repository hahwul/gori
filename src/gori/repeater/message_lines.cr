require "digest/sha256"
require "../proxy/codec/content_decode"
require "../env"
require "../utf8"

module Gori
  module Repeater
    # head + body → plain display lines, shared by the Repeater response diff and the
    # Comparer tab so neither duplicates the decode/split logic. `decode` de-gzips/
    # de-chunks the body for a readable diff (responses only); request bytes are
    # passed through raw so a request comparison stays byte-faithful.
    module MessageLines
      extend self

      # NUL within the leading bytes ⇒ treat the body as binary (git/grep's detector).
      # Bounded so a multi-MiB body is O(1) to classify.
      BINARY_SNIFF_LIMIT = 8192

      # No "press x"/hex-view pointer here, unlike the History detail pane's placeholder:
      # this text is shared by the Comparer tab (no hex view; `x` there selects the diff
      # row instead — see `comparer.select-line`) and by the non-interactive CLI/MCP
      # `compare` output, where no keypress applies at all.

      # The head, a blank separator, then the body — each split into rstripped lines.
      # A BINARY body (NUL in its prefix) is shown as a one-line placeholder, never as
      # text: rendering raw non-UTF-8 bytes here (Comparer + the Repeater response diff)
      # reintroduced PR#86's terminal corruption — accidental wide/emoji graphemes among
      # the bytes desync the terminal's cursor tracking. Text lines are scrubbed too.
      #
      # `error` (a flow's `state: error` reason — Sandbox-blocked, connection refused, etc.)
      # is prepended as its own line, same placement as `gori run show`'s "error: …" line.
      # Without it, an errored flow has no head/body at all and this returns an empty array,
      # so a diff against it renders as an unexplained "response removed" — every line of the
      # OTHER side deleted, with no hint why — instead of showing the actual, more useful fact.
      #
      # A source holding the request as ONE wire blob (a Repeater send, a fuzz row) splits it
      # with `Env.split_head_body` first, or its body reaches here as part of the HEAD and skips
      # the binary / UTF-8 handling. That split is deliberately NOT applied in here: a captured
      # head that simply has no body can hold a bare-LF blank line INSIDE it (the proxy ends a
      # head only at CRLFCRLF), and splitting there would misread the rest of it as a body.
      #
      # `body_text` is the body laid out another way (`MessageDiff` re-indents JSON). It replaces
      # the body's own lines only: the notes below still describe the body itself.
      #
      # `limit` stops after that many lines, for a caller that reads no further
      # (`Diff::LINES_READ`): a multi-MB body is otherwise split into 100,000 Strings of which
      # a diff compares 1,500. A list cut there is a plain prefix, so it carries no notes: they
      # follow the last line.
      #
      # `tail_note` is for a caller that decoded the body itself; `decode` works it out here.
      def of(head : Bytes?, body : Bytes?, *, decode : Bool, error : String? = nil,
             body_text : String? = nil, limit : Int32 = Int32::MAX, tail_note : String? = nil, reuse : Array(String)? = nil) : Array(String)
        b = decode ? display_body(head, body) : body
        lines = error ? ["error: #{error}"] : [] of String
        header = append_head_lines(lines, head, limit)
        return lines if header.cut?
        if b && !b.empty?
          # Only when the head did not already end in one — see `append_head_lines`. A source that
          # hands the WHOLE message over as `head` (a Repeater send, a fuzz row: one wire blob,
          # `body` nil) carries its own separator, and a source that splits the two does now
          # as well, so both shapes of the SAME message produce the same lines. They did not:
          # a captured request diffed against the Repeater re-send of it reported two changed
          # lines — both of them blank — over byte-identical requests.
          lines << "" unless lines.last?.try(&.empty?)
          if binary?(b)
            lines << "— binary body (#{b.size} bytes, sha256 #{short_digest(b)}) — not shown as text —"
          else
            result = append_lines(lines, body_text.try(&.to_slice) || b, limit, reuse)
            return lines if result.cut?
            append_notes(lines, "body", b, result, crlf_expected: false, alternate: !body_text.nil?)
          end
        end
        append_notes(lines, "head", head, header, crlf_expected: true) if head
        tail = decode ? tail_note(head, body) : tail_note
        tail.try { |note| lines << note }
        lines
      end

      # The identity line for what a chunked body carries after its last chunk, which the
      # de-chunked body leaves out: two responses that differ only there are not the same.
      def tail_note(head : Bytes?, body : Bytes?) : String?
        return unless tail = Proxy::Codec::ContentDecode.chunked_tail(head, body)
        "— #{tail.size} byte#{"s" if tail.size != 1} after the last chunk (not shown), sha256 #{short_digest(tail.bytes)} —"
      end

      # A scrub maps every invalid byte to the same U+FFFD, so two bodies differing only in those
      # bytes, or two heads (`X-Name: caf\xE9` and `caf\xE8`), would split to identical lines. The
      # digest line is what tells them apart; valid UTF-8 never gets one.
      private def append_notes(lines : Array(String), name : String, bytes : Bytes, split : SplitResult, *,
                               crlf_expected : Bool, alternate : Bool = false) : Nil
        # A substitute display must not change the note on the original bytes.
        repaired = alternate ? !Utf8.valid?(bytes) : split.repaired?
        if repaired
          lines << "— #{name} is not valid UTF-8 (shown with �), sha256 #{short_digest(bytes)} —"
        end
        eol_note(name, bytes, crlf_expected: crlf_expected).try { |n| lines << n }
      end

      # `append_lines` drops the CRs ending a line, so CRLF vs LF, or a CR moved from one line to
      # the next, would split to identical lines and compare as "no differences" — the very
      # bytes a smuggling or CRLF-injection test is about (#1674). This is the identity line for
      # them. Nothing is said for the section's ordinary convention (CRLF for a head, LF for a
      # body), and a uniform other one is named without a digest, so two CRLF heads or two
      # CRLF multipart bodies still diff only where their content differs. A mix, a doubled CR
      # or a trailing bare CR carries a digest, as the #1162 notes above do — of the section's
      # CR and LF bytes alone, not the whole section: where the projected lines agree, that
      # sequence is what pins the dropped CRs, and a digest of everything would change with
      # every content edit and count the note as one more changed line.
      private def eol_note(name : String, bytes : Bytes, *, crlf_expected : Bool) : String?
        # LF is the usual body convention. Without a CR there can
        # be no mixed endings or discarded carriage returns to report.
        return if !crlf_expected && !bytes.index(0x0d_u8)
        crlf, lf, odd = eol_counts(bytes)
        if odd || (crlf > 0 && lf > 0)
          eols = String.build { |io| bytes.each { |b| io.write_byte(b) if b == 0x0Du8 || b == 0x0Au8 } }
          "— #{name} has mixed line endings (CRs not shown), sha256 #{short_digest(eols.to_slice)} —"
        elsif crlf > 0 && !crlf_expected
          "— #{name} line endings are CRLF —"
        elsif lf > 0 && crlf_expected
          "— #{name} line endings are bare LF —"
        end
      end

      # CRLF and bare-LF line ends, and whether any CR beyond a CRLF's one was dropped too (a
      # doubled CR before an LF, or a trailing CR with no LF after it).
      private def eol_counts(bytes : Bytes) : {Int32, Int32, Bool}
        crlf = lf = 0
        odd = bytes.size > 0 && bytes[bytes.size - 1] == 0x0Du8
        from = 0
        while i = bytes.index(0x0Au8, from)
          if i > 0 && bytes[i - 1] == 0x0Du8
            crlf += 1
            odd = true if i > 1 && bytes[i - 2] == 0x0Du8
          else
            lf += 1
          end
          from = i + 1
        end
        {crlf, lf, odd}
      end

      # These lines are a DISPLAY projection, and every diff consumer (Comparer, CLI/MCP
      # `compare`) decides equality on them. So wherever the projection drops bytes — a binary
      # body collapsed to one placeholder, invalid UTF-8 scrubbed to U+FFFD — the line has to
      # carry the bytes' identity, or two different bodies of one size compare as "no
      # differences" (#1162). 16 hex digits: an identity for a diff, not a security claim.
      private def short_digest(bytes : Bytes) : String
        Digest::SHA256.hexdigest(bytes)[0, 16]
      end

      private enum SplitResult
        Complete
        Repaired
        Cut
      end

      # The head's lines, WITHOUT the empty trailing field `split` leaves behind for its final
      # newline. That field is an artifact of the split, not a line of the message; dropping it
      # leaves the head's own terminating BLANK LINE as the last entry, which is exactly the
      # head/body separator — so it is stated once instead of three times (blank line, split
      # artifact, appended separator).
      private def append_head_lines(lines : Array(String), head : Bytes?, limit : Int32) : SplitResult
        return SplitResult::Complete unless head
        result = append_lines(lines, head, limit)
        lines.pop if !result.cut? && head.size > 0 && head[head.size - 1] == 0x0Au8
        result
      end

      private def binary?(bytes : Bytes) : Bool
        n = {bytes.size, BINARY_SNIFF_LIMIT}.min
        !bytes[0, n].index(0_u8).nil?
      end

      # A body decoded for display (gzip/deflate/br/zstd + de-chunk), or the raw body
      # when there's nothing to decode.
      def display_body(head : Bytes?, body : Bytes?) : Bytes?
        decoded, _ = Proxy::Codec::ContentDecode.decode(head, body)
        decoded || body
      end

      def bytes_to_lines(bytes : Bytes?) : Array(String)
        lines = [] of String
        append_lines(lines, bytes) if bytes
        lines
      end

      # CR and LF cannot be part of a multibyte character. Remember
      # repairs as we split, so a complete section needs no second check.
      # A cut section has no notes, even when its prefix needed repair.
      #
      # Invalid UTF-8 is scrubbed to U+FFFD (width 1) so a stray non-UTF-8 byte in an
      # otherwise-text body can't smuggle a wide/emoji grapheme that desyncs the terminal cursor
      # (the same guard the History detail view applies). Line by line, since no character
      # spans an LF, and through `Utf8`, which charges a valid line only the check.
      private def append_lines(lines : Array(String), bytes : Bytes, limit : Int32 = Int32::MAX,
                               reuse : Array(String)? = nil) : SplitResult
        result = SplitResult::Complete
        from = 0
        while lines.size < limit
          stop = bytes.index(0x0Au8, from) || bytes.size
          last = stop
          while last > from && bytes.unsafe_fetch(last - 1) == 0x0Du8
            last -= 1
          end
          part = bytes[from, last - from]
          if part.empty?
            lines << ""
          elsif Utf8.valid?(part)
            # Equality and JSON output read bytes. Let String compute
            # the character count only for rows that need it.
            match = reuse.try(&.[lines.size]?)
            lines << (match && match.to_slice == part ? match : String.new(part))
          else
            result = SplitResult::Repaired
            lines << Utf8.scrub(part)
          end
          return result if stop == bytes.size
          from = stop + 1
        end
        SplitResult::Cut
      end
    end
  end
end
