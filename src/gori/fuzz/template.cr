require "../ascii_bytes"
require "../decoder"
require "../repeater/legacy_group"
require "../proxy/ws/frame" # OP_TEXT — `auto_mark_payload` marks text frames only

module Gori::Fuzz
  # A base request with marked payload positions. The marked TEXT is the single
  # source of truth (re-parsed each run), so it stays robust to edits — gori's
  # TextArea has no selection model. Markers are Burp/ffuf-style `§…§`; `§§` is a
  # literal `§`; an unbalanced trailing `§` is treated as literal text. The text
  # between a marker pair is that position's DEFAULT (used for inactive positions in
  # Sniper, and as the seed the user edits over).
  #
  # The template keeps wire-form CRLF line endings so `render` produces a sendable
  # request byte-for-byte (only the payload spans differ between variations).
  #
  # `parse` and `render` are BYTE-oriented, so a request body that is not valid UTF-8
  # survives them intact. They used to iterate `marked.chars`, and Crystal's char iteration
  # substitutes U+FFFD for every invalid byte — so a captured body carrying a raw 0x80-0xFF
  # run (a protobuf/gRPC frame, a gzip'd or otherwise binary POST, a latin-1 form field) came
  # out of `render` with each of those bytes replaced by a THREE-byte replacement character.
  # Every request the sweep sent was a different length from the one the operator seeded it
  # with, under a Content-Length recomputed to match the corruption, and nothing said so.
  # Scrubbing at load time only moves that corruption earlier; this is where it has to stop.
  struct Template
    MARKER = '§'
    # Value|chain delimiter inside a marker: `§value¦chain§`. NOT '|' — the Decoder
    # chain syntax already uses '|'/','/'>'  as step separators, so the boundary must
    # be a char the chain never contains. `¦¦` escapes a literal `¦`, mirroring `§§`.
    CHAIN_SEP = '¦'

    # UTF-8 encodings of the two delimiters, for the byte scan. Matching these two-byte
    # sequences is exactly as precise as matching the chars was: UTF-8 is self-synchronizing
    # and 0xC2 is a LEAD byte, never a continuation (continuations are 0x80..0xBF), so
    # `C2 A7` inside well-formed text can only ever be `§`.
    MARKER_BYTES    = Bytes[0xC2_u8, 0xA7_u8]
    CHAIN_SEP_BYTES = Bytes[0xC2_u8, 0xA6_u8]

    record Position, index : Int32, default : String, chain : String = ""

    getter segments : Array(String) # literal runs; size == positions.size + 1
    getter positions : Array(Position)
    getter? http2 : Bool

    def initialize(@segments : Array(String), @positions : Array(Position), @http2 : Bool)
    end

    # The result of scanning one marker's interior (see scan_interior): the decoded
    # {default, chain}, whether a chain part was opened (a bare `¦` seen — needed to
    # rebuild an unbalanced marker faithfully), whether the closing § was found, and the
    # BYTE index just past the closing § (or n when unbalanced).
    private record InteriorScan, default : String, chain : String,
      chained : Bool, closed : Bool, next_i : Int32

    # Branch-for-branch the scan it has always been — escaped `§§`, the `¦` value|chain
    # split, the unbalanced-trailing-`§` tail-fold — over BYTES rather than chars, so a
    # non-UTF-8 body passes through untouched. Every offset here is a byte offset; the
    # CHARACTER offsets the TUI highlight needs stay in `marked_spans`, which reads the
    # editor's (already well-formed) text.
    def self.parse(marked : String, http2 : Bool = false) : Template
      segs = [] of String
      defs = [] of {String, String} # {default, chain}
      lit = IO::Memory.new
      bytes = marked.to_slice
      n = bytes.size
      i = 0
      while i < n
        if !marker_at?(bytes, i)
          stop = next_lead(bytes, i + 1)
          lit.write(bytes[i, stop - i])
          i = stop
        elsif marker_at?(bytes, i + 2) # escaped literal §
          lit.write(MARKER_BYTES)
          i += 4
        else
          s = scan_interior(bytes, i, n)
          if s.closed
            segs << String.new(lit.to_slice)
            lit = IO::Memory.new
            defs << {s.default, s.chain}
          else # unbalanced trailing § → literal text, opens no position (no truncation:
            # the § + interior fold into `lit` so render's positions.size+1 segments keep it)
            lit.write(MARKER_BYTES)
            lit << s.default
            if s.chained
              lit.write(CHAIN_SEP_BYTES)
              lit << s.chain
            end
          end
          i = s.next_i
        end
      end
      segs << String.new(lit.to_slice)
      positions = defs.map_with_index { |(d, ch), k| Position.new(k, d, ch) }
      new(segs, positions, http2)
    end

    # Is the two-byte `§` encoding at byte offset `i`? Bounds-checked, so it answers false
    # rather than raising at the end of the slice (the `chars[i + 1]?` this replaced).
    private def self.marker_at?(bytes : Bytes, i : Int32) : Bool
      i >= 0 && i + 1 < bytes.size && bytes[i] == 0xC2_u8 && bytes[i + 1] == 0xA7_u8
    end

    # Where the next `§` or `¦` can start at or after `from`: both open with 0xC2. The scans here
    # run over a whole request, so they hop between those bytes (memchr) instead of stepping.
    private def self.next_lead(bytes : Bytes, from : Int32) : Int32
      from < bytes.size ? bytes.index(0xC2_u8, from) || bytes.size : bytes.size
    end

    private def self.chain_sep_at?(bytes : Bytes, i : Int32) : Bool
      i >= 0 && i + 1 < bytes.size && bytes[i] == 0xC2_u8 && bytes[i + 1] == 0xA6_u8
    end

    # Scan from the opening § at byte offset `open` to the matching close, decoding `§§`→§
    # and `¦¦`→¦; the first bare `¦` splits the interior into value|chain. Returns the decoded
    # parts even when unbalanced (closed: false), so parse can fold them back as literal.
    private def self.scan_interior(bytes : Bytes, open : Int32, n : Int32) : InteriorScan
      j = open + 2
      val = IO::Memory.new
      chn = IO::Memory.new
      in_chain = false
      while j < n
        if marker_at?(bytes, j)
          if marker_at?(bytes, j + 2) # §§ inside a marker → literal §
            (in_chain ? chn : val).write(MARKER_BYTES)
            j += 4
            next
          end
          return InteriorScan.new(String.new(val.to_slice), String.new(chn.to_slice), in_chain, true, j + 2)
        elsif chain_sep_at?(bytes, j)
          if chain_sep_at?(bytes, j + 2) # ¦¦ inside a marker → literal ¦
            (in_chain ? chn : val).write(CHAIN_SEP_BYTES)
            j += 4
            next
          end
          in_chain ? chn.write(CHAIN_SEP_BYTES) : (in_chain = true) # 1st bare ¦ splits value|chain; a 2nd is literal
          j += 2
          next
        end
        stop = next_lead(bytes, j + 1)
        (in_chain ? chn : val).write(bytes[j, stop - j])
        j = stop
      end
      InteriorScan.new(String.new(val.to_slice), String.new(chn.to_slice), in_chain, false, n)
    end

    def position_count : Int32
      @positions.size
    end

    # The BYTE twin of `marked_spans`: the `[start, end)` BYTE offsets of every CLOSED
    # `§…§` region in `bytes`, INCLUDING both delimiters, under `parse`'s exact escape
    # rules (`§§` is a literal, never an opener nor a closer; an unbalanced trailing `§`
    # yields no span and ends the scan). The chain separator `¦` is irrelevant here —
    # only `§` opens or closes a region.
    #
    # It exists because `marked_spans` walks `text.chars`, and a caller working on a
    # CAPTURE's bytes (`--flow`, MCP `flow_id`) may not hold valid UTF-8 — the exact
    # U+FFFD corruption the BYTE-SAFETY note under `split_raw_interior` is about. Used by
    # `Plan.wrap_token` to leave an occurrence that is already inside a marker alone.
    def self.marked_byte_spans(bytes : Bytes) : Array({Int32, Int32})
      spans = [] of {Int32, Int32}
      n = bytes.size
      i = 0
      while i < n
        if !marker_at?(bytes, i)
          i = next_lead(bytes, i + 1)
        elsif marker_at?(bytes, i + 2) # escaped literal § — not an opener
          i += 4
        else
          s = scan_interior(bytes, i, n)
          break unless s.closed # unbalanced trailing § opens no position (parse folds it)
          spans << {i, s.next_i}
          i = s.next_i
        end
      end
      spans
    end

    # The indices of the positions whose splice point lands in a PERCENT-ENCODED region of
    # the request: the request-target's query string, or an
    # `application/x-www-form-urlencoded` body. A path segment, a JSON or otherwise raw
    # body, a header and a cookie value are NOT in that set — a `%3C` in any of them is a
    # different test than the operator marked, and cookies have their own quoting rules.
    #
    # A structural FACT about this template, not a decision: `Fuzz::AutoEncode` owns the
    # decision (whether the run encodes for these positions at all) and `Fuzz::Plan.build`
    # takes it. Computed off the BASELINE rendering — every position spliced with its own
    # default — rather than off the marked text, so a `§…§` the TUI editor holds, a
    # `--mark TOKEN` the CLI wrapped and an `--auto` marker all land on the same byte
    # offsets: the ones the wire will actually carry.
    def urlencoded_positions : Array(Int32)
      hits = [] of Int32
      return hits if @positions.empty?
      raw, spans = render_spans(default_payloads)
      query = Template.query_range(raw)
      form = Template.form_body_range(raw)
      spans.each_with_index do |(a, _), k|
        hits << k if Template.in_range?(query, a) || Template.in_range?(form, a)
      end
      hits
    end

    # `[start, end)` byte range of the request-target's query string (the bytes AFTER the
    # first `?`), or nil when the first line carries none. Bytes, not chars: a body's
    # non-UTF-8 run must never decide where the request line ends.
    protected def self.query_range(raw : Bytes) : {Int32, Int32}?
      eol = byte_index(raw, 0x0A_u8, 0, raw.size) || raw.size
      eol -= 1 if eol > 0 && raw[eol - 1] == 0x0D_u8
      sp1 = byte_index(raw, 0x20_u8, 0, eol)
      return nil unless sp1
      # No second space (an HTTP/0.9-shaped or truncated line) → the target runs to the end
      # of the line, which is still the right region to encode into.
      stop = byte_index(raw, 0x20_u8, sp1 + 1, eol) || eol
      q = byte_index(raw, 0x3F_u8, sp1 + 1, stop)
      q ? {q + 1, stop} : nil
    end

    # `[start, end)` byte range of the body when the body is form-urlencoded, else nil.
    protected def self.form_body_range(raw : Bytes) : {Int32, Int32}?
      split = head_body_split(raw)
      return nil unless split
      head_len, body_start = split
      return nil if body_start >= raw.size
      head = String.new(raw[0, head_len])
      body = String.new(raw[body_start, raw.size - body_start])
      urlencoded_body?(head, body) ? {body_start, raw.size} : nil
    end

    # `{head length, body start}` at the blank line, CRLFCRLF or bare LFLF, or nil for a
    # head-only request. `head length` excludes the terminator, matching what `auto_mark`
    # hands `mark_body` so `header_value` reads the same head on both roads.
    private def self.head_body_split(raw : Bytes) : {Int32, Int32}?
      i = 0
      while i + 1 < raw.size
        if raw[i] == 0x0D_u8 && raw[i + 1] == 0x0A_u8 && raw[i + 2]? == 0x0D_u8 && raw[i + 3]? == 0x0A_u8
          return {i, i + 4}
        elsif raw[i] == 0x0A_u8 && raw[i + 1] == 0x0A_u8
          return {i, i + 2}
        end
        i += 1
      end
      nil
    end

    # First `byte` in `raw[from...to]`, or nil. (`Slice#index` has no upper bound, and every
    # scan here is line- or target-scoped.)
    private def self.byte_index(raw : Bytes, byte : UInt8, from : Int32, to : Int32) : Int32?
      i = from
      while i < to
        return i if raw[i] == byte
        i += 1
      end
      nil
    end

    protected def self.in_range?(range : {Int32, Int32}?, offset : Int32) : Bool
      return false unless range
      offset >= range[0] && offset <= range[1]
    end

    # The `[start, end)` CHARACTER offsets (into `text`) of every CLOSED `§…§`
    # region, in marker order, INCLUDING both `§` delimiters. 1:1 with
    # `parse(text).positions` — same `§§`-escape and unbalanced-trailing-§ rules — so
    # a highlight built from these covers exactly the bytes that get fuzzed. An
    # unbalanced trailing `§` yields NO span (parse folds it into literal text).
    # Offsets index `text.chars`; feed the SAME LF-joined string the editor holds
    # (`TextArea#text`), never the CRLF wire form. (Used for the TUI marker tint; the
    # scan is branch-for-branch identical to `parse` above, minus the literal building,
    # so `render`'s byte-exact path stays untouched.)
    def self.marked_spans(text : String) : Array({Int32, Int32})
      marker_regions(text).map { |(open, _, close)| {open, close + 1} }
    end

    def default_payloads : Array(String)
      @positions.map(&.default)
    end

    # Splice payloads into the marked positions. `payloads.size` must equal
    # `position_count`. Bytes are returned BEFORE any Content-Length sync.
    def render(payloads : Array(String)) : Bytes
      render_spans(payloads)[0]
    end

    # `render`, plus the byte span `[start, end)` each payload occupies in the result.
    #
    # The spans exist so a send seam can tell TEMPLATE bytes from PAYLOAD bytes. Everything
    # downstream of here sees one flat request, which is how `$TOKEN` as a payload came to be
    # replaced by the live session token: `Env.expand_bindings` scans the whole message by
    # design, and nothing between the splice and the socket knew which bytes the operator had
    # nominated as the thing under test. Computed here rather than re-derived later because
    # this is the only place that knows — a payload can contain any bytes, including the
    # segment text around it.
    def render_spans(payloads : Array(String)) : {Bytes, Array({Int32, Int32})}
      # Pre-size to the exact output length (segments + payloads, both written once) so a
      # KB-scale request doesn't regrow the default 64B buffer 64→128→…→N every emit on the
      # fuzz build path. bytesize is O(1) and both arrays are tiny (position_count+1); on the
      # parse contract (segments.size == positions.size + 1) the sum is exact, and off-contract
      # it can only OVER-estimate (fewer segments written) — never under, so never a truncation.
      io = IO::Memory.new(@segments.sum(&.bytesize) + payloads.sum(&.bytesize))
      spans = Array({Int32, Int32}).new(payloads.size)
      io << @segments[0]?
      payloads.each_with_index do |p, k|
        start = io.pos.to_i32
        io << p
        # An EMPTY payload gets an empty span rather than none: the list stays 1:1 with
        # `payloads` (a consumer indexes it), and a zero-width range matches nothing.
        spans << {start, io.pos.to_i32}
        io << @segments[k + 1]?
      end
      {io.to_slice, spans}
    end

    # Map each payload through its position's Decoder chain (empty chain = identity),
    # returning a new payload array to feed `render`. A chain that fails on THIS payload — a
    # step that raised on these bytes, or output over MAX_OUT — leaves that value
    # UNTRANSFORMED (Decoder.run never raises). This is the VALUES-only view, for callers that
    # do not report a per-row chain failure — the baseline/calibration seeds and the Repeater
    # preview, which shows the same rendered bytes it sends. A REPORTED fuzz request uses
    # `apply_chains_reported`, which also returns the named reason so the row can carry it
    # rather than passing a wrong-on-the-wire request off as clean.
    #
    # What this must NOT be reached with is a chain that could never run at all — an unknown
    # token, or a saved chain the library registered as unusable (recursive, past MAX_TOKENS).
    # Those are a property of the TEMPLATE, not of a payload, so they are refused once at
    # `Fuzz::Plan.build` (`refuse_unrunnable_chains`) before the first dial. What is left is
    # genuinely per-payload — `base64-decode` over a payload that isn't base64, `shell-escape`
    # over a non-UTF-8 payload — where the next payload may well succeed and there is nothing
    # to refuse up front. Decoder works on Bytes but the template splices Strings, so the
    # transformed bytes are rewrapped with String.new — encoders (base64/url/hex/hash/escape)
    # stay ASCII; a decoder that produces raw bytes may lose fidelity, the same limit binary
    # bodies already have.
    #
    # `run_hooks: false` is for a caller that REPLAYS a chain for DISPLAY rather than to put
    # bytes on a socket. Since #818 a chain step can be an `exec:` — the operator's own
    # command — and a display replay forks it: the Repeater's Content-Length reflection runs
    # on every keystroke, a Fuzzer result row re-renders on every selection. Neither is a
    # send, and a hook is by definition allowed to have side effects. See `Decoder.run`.
    def apply_chains(payloads : Array(String), registry : Decoder::Registry,
                     run_hooks : Bool = true) : Array(String)
      apply_chains_reported(payloads, registry, run_hooks).map(&.[0])
    end

    # Whether any position's `¦chain` would run an EXTERNAL COMMAND (#818). The question a
    # surface asks BEFORE it replays chains for display: with `run_hooks: false` such a step is
    # withheld, so the value it renders is missing a transform and the surface has to say so.
    #
    # Through the registry rather than by scanning for the `exec:` marker, for the reason
    # `Decoder.chain_runs_commands?` documents: a saved chain is callable BY NAME and its token
    # says nothing about what is inside it. One home for the question — `RepeaterView`'s
    # Content-Length reflection and `FuzzerView`'s row reconstruction both ask it here, and
    # `GrpcFieldTemplate` / `WsScript` through the class-method form.
    def runs_commands?(registry : Decoder::Registry) : Bool
      Template.runs_commands?(@positions, registry)
    end

    def self.runs_commands?(positions : Array(Position), registry : Decoder::Registry) : Bool
      positions.any? { |pos| !pos.chain.empty? && Decoder.chain_runs_commands?(registry, pos.chain) }
    end

    # The chains behind that yes, for a surface that names them to whoever has to allow them.
    def self.command_chains(positions : Array(Position), registry : Decoder::Registry) : Array(String)
      positions.map(&.chain).select { |c| !c.empty? && Decoder.chain_runs_commands?(registry, c) }.uniq!
    end

    # The same chains in every request `text` holds: an old `%%%` group is split into a tab each,
    # where a marker one request leaves open no longer covers the next one's.
    def self.command_chains(text : String, registry : Decoder::Registry = Decoder.shared_registry) : Array(String)
      return [] of String unless marker_bytes_in?(text.to_slice)
      [text].concat(Repeater::LegacyGroup.split(text) || [] of String)
        .flat_map { |t| command_chains(parse(t).positions, registry) }.uniq!
    end

    # The step of a `command_chains` entry to show whoever must allow it: the command itself,
    # which the front of a long chain can push off the line.
    def self.command_step(chain : String, registry : Decoder::Registry = Decoder.shared_registry) : String
      Decoder.parse_spec(chain).find { |step| Decoder.chain_runs_commands?(registry, step) } || chain
    end

    # Which of `chains` the bytes a buffer was seeded from already spell. A page can write
    # `§x¦exec:…§` itself, or `x¦exec:…` for a marker to close over, and neither is the
    # operator's chain. Compared without whitespace and escapes, since `parse` folds both.
    def self.captured_chains(chains : Array(String), captured : String) : Array(String)
      return chains if chains.empty?
      seed = chain_spelling(captured)
      chains.select { |c| seed.includes?(chain_spelling("#{CHAIN_SEP}#{c}")) }
    end

    private def self.chain_spelling(s : String) : String
      s.scrub.delete { |c| c.whitespace? || c == MARKER }.squeeze(CHAIN_SEP)
    end

    # Like `apply_chains`, but returns `{value, chain_error}` per payload: the transformed
    # value AND — when the chain FAILED on THIS payload — the named reason it did not run
    # (nil when it ran, or when there was no chain). The value in the failing case is the
    # payload UNTRANSFORMED, a different request than the operator declared, so the reason
    # rides out with it: a per-request `Fuzz::Result` already carries `error`/`retried`, so
    # `chain_error` lands beside them and is counted in the run's error tally rather than
    # swallowed under `0 errors` (#567/H3 Finding 1). Kept separate from `apply_chains` so the
    # Repeater preview and baseline seeds — which have no per-row surface — need no change.
    def apply_chains_reported(payloads : Array(String), registry : Decoder::Registry,
                              run_hooks : Bool = true,
                              name_chain : Bool = true) : Array({String, String?})
      Template.apply_chains_reported(@positions, payloads, registry, run_hooks, name_chain)
    end

    # The same pass over an EXPLICIT position list, for a composite whose positions do not all
    # live in one `Template` — `Fuzz::WsScript`, whose global position space spans a handshake
    # template and one per outbound frame. A class method rather than a second copy inside the
    # script: a `¦chain` that ran one way on an HTTP sweep and another on a WebSocket one would
    # be exactly the drift `Codec::Http1.request_token_safe?`'s "one home" rule names, and the
    # failure wording below is operator-facing text that must not fork.
    #
    # `name_chain: false` drops the `chain '<spec>' step '<name>' …` frame and returns the
    # failing STEP's own sentence. For a caller whose refusal already opens by naming the
    # chain — `RepeaterView#refuse_failed_chains`, whose envelope is "§…§ chain cannot run:" —
    # the framed form stutters ("chain cannot run: chain 'x' step 'x' failed: …"). A fuzz ROW
    # keeps the frame, because there the spec is nowhere else on screen.
    # TWO passes, and the order is a REFUSAL-BEFORE-SIDE-EFFECT rule (#851/#852). Since #818 a
    # `¦chain` step can be an `exec:` — the operator's own command, run with their privileges
    # and allowed to have side effects — so a template with one hook marker and one PURE marker
    # that fails on its value used to fire the hook and only THEN have the pure failure refuse
    # the send (`RepeaterView#refuse_failed_chains` reads this report). A refusal decidable
    # WITHOUT a side effect must be decided before any side effect happens (the same rule
    # `Fuzz::Plan.refuse_unrunnable_chains` states one level up, for the template-level refusal).
    #
    # So pass 1 runs every position whose chain forks nothing — the pure chains, the no-chain
    # positions, and (when `run_hooks: false`) the command chains too, whose command step is
    # WITHHELD, not run. If any of those FAILED, the deferred command positions in pass 2 are
    # left UNTRANSFORMED with no reason: the pure failure is the one to report (its caller
    # refuses, or the row already carries it), and running the command anyway would be the
    # side effect this ordering exists to avoid. With no pure failure, pass 2 runs the commands
    # exactly as before. A position maps 1:1 to its index across both passes.
    def self.apply_chains_reported(positions : Array(Position), payloads : Array(String),
                                   registry : Decoder::Registry,
                                   run_hooks : Bool = true,
                                   name_chain : Bool = true) : Array({String, String?})
      # Pass 1: everything decidable with NO side effect. A `nil` slot is a DEFERRED command
      # chain — a side effect only when hooks may fire; with `run_hooks: false` its command step
      # is withheld inside `Decoder.run`, so it is decidable now like any pure chain.
      settled = payloads.map_with_index do |p, k|
        spec = positions[k]?.try(&.chain)
        if spec.nil? || spec.empty?
          {p, nil}
        elsif run_hooks && Decoder.chain_runs_commands?(registry, spec)
          nil
        else
          apply_one_chain(spec, p, registry, run_hooks, name_chain)
        end
      end
      # A non-nil reason among the pass-1 entries is a chain that did not run on its value. One
      # such failure and the whole render is refused (send path) or the row is already an error
      # (fuzz), so the deferred commands must not fire.
      pure_failed = settled.any? { |r| r && r[1] }
      settled.map_with_index do |r, k|
        next r if r
        spec = positions[k].chain
        pure_failed ? {payloads[k], nil} : apply_one_chain(spec, payloads[k], registry, run_hooks, name_chain)
      end
    end

    # One position's chain over one payload: the transformed value, or the untransformed value
    # plus the named reason it did not run. `Decoder.run` never raises (see `apply_chains`).
    private def self.apply_one_chain(spec : String, payload : String, registry : Decoder::Registry,
                                     run_hooks : Bool, name_chain : Bool) : {String, String?}
      res = Decoder.run(registry, payload.to_slice, spec, run_hooks: run_hooks)
      if res.ok? && (o = res.output)
        {String.new(o), nil}
      else
        {payload, name_chain ? chain_failure_reason(spec, res) : chain_failure_detail(res)}
      end
    end

    # A named, operator-facing reason a chain did not run on a payload, in the shape
    # `gori run decoder` already prints one screen away — "chain '<spec>' step '<name>'
    # failed: <message>" — so the row says WHY the payload went out raw, not merely that it
    # did. Read-only over Decoder's public `ChainResult` (the codec package owns that struct).
    private def self.chain_failure_reason(spec : String, res : Decoder::ChainResult) : String
      if (i = res.failed_at) && (step = res.steps[i]?)
        # A step WITHHELD by `run_hooks: false` did not fail — it was never run, on purpose —
        # and "failed" about the operator's own command reads as "your command is broken".
        # It is the only Skipped step that carries a reason (the ones behind a stop do not).
        if step.state.skipped? && (why = step.error)
          return "chain '#{spec}' step '#{step.name}': #{why}"
        end
        detail = step.error || (step.state.unknown? ? "unknown converter" : "failed")
        "chain '#{spec}' step '#{step.name}' failed: #{detail}"
      else
        "chain '#{spec}' produced no output"
      end
    end

    # The same fact with the chain named ONCE — by the caller, not here. `<step>: <detail>`,
    # which is the shape `Fuzz::Plan`'s template-level items already use, so a Repeater refusal
    # listing both kinds reads as one list rather than two grammars.
    private def self.chain_failure_detail(res : Decoder::ChainResult) : String
      if (i = res.failed_at) && (step = res.steps[i]?)
        detail = step.error || (step.state.unknown? ? "unknown converter" : "failed")
        "#{step.name}: #{detail}"
      else
        "chain produced no output"
      end
    end

    # ── Marking helpers (shared by the TUI editor and the CLI) ────────────────────

    # PROVENANCE, for a SEED path: neutralise every `§` in bytes that arrived off the WIRE,
    # by doubling it into the `§§` escape `parse` already folds back to a single literal `§`.
    #
    # `§` is U+00A7 — ordinary text, ubiquitous in German and legal bodies — so a capture
    # carries it for reasons that have nothing to do with gori. Dropped into a template
    # buffer raw, a captured `§…§` pair IS the injection-position syntax: the site's own
    # text becomes a position nobody marked, and a run replaces it with every payload in the
    # set. Escaping keeps the bytes (`render` puts the single `§` back on the wire) and
    # leaves the buffer honest — the operator can still delete a `§` to mark it deliberately.
    #
    # Returns `raw` ITSELF when there is no `§` in it, so the overwhelmingly common seed is
    # byte-identical and allocation-free.
    def self.escape_literal_markers(raw : Bytes) : Bytes
      return raw unless marker_bytes_in?(raw)
      io = IO::Memory.new(raw.size + 8)
      i = 0
      while i < raw.size
        if raw[i] == MARKER_BYTES[0] && i + 1 < raw.size && raw[i + 1] == MARKER_BYTES[1]
          io.write(MARKER_BYTES) # §§ — one literal § again after `parse`
          io.write(MARKER_BYTES)
          i += 2
        else
          io.write_byte(raw[i])
          i += 1
        end
      end
      io.to_slice
    end

    # The `Env.expand(splice:)` hook for a template that `parse` reads after expansion: each
    # substituted value is escaped for the spot its token sits in, so `parse` gives back exactly
    # the value's bytes and never a position or a `¦chain` the template did not spell.
    #
    # An env value is data. Spliced in raw, a value carrying `§…§` added a position nobody
    # marked, and one carrying `§x¦exec:…§` armed a command when the value changed after the
    # template was checked. Outside a marker only `§` is syntax (`¦` is ordinary text there);
    # inside one, `¦` splits the value from its chain, so both are doubled. A token in a marker's
    # CHAIN part is still chain text, as the operator spelled it, but it cannot close the marker.
    #
    # The regions are read off `marked` itself, before expansion: a token is ASCII, so the
    # structure is the same on either side — EXCEPT where a value begins or ends with `§` beside
    # a delimiter, which `parse`'s left-to-right `§§` pairing merges whatever the escaping. A
    # caller therefore checks the result with `Plan.env_splice_refusal` and refuses that case.
    def self.literal_splice(marked : String) : (String, Int32 -> String)
      regions = splice_regions(marked.to_slice)
      ->(value : String, at : Int32) do
        return value unless value.includes?(MARKER) || value.includes?(CHAIN_SEP)
        if regions.any? { |(open, stop)| open < at < stop }
          value.gsub(MARKER.to_s, "#{MARKER}#{MARKER}").gsub(CHAIN_SEP.to_s, "#{CHAIN_SEP}#{CHAIN_SEP}")
        else
          value.gsub(MARKER.to_s, "#{MARKER}#{MARKER}")
        end
      end
    end

    # `[open, stop)` BYTE ranges of every marker region `parse` would open in `bytes`, closed or
    # not (an unbalanced trailing `§` runs to the end and still decodes `§§`/`¦¦` in its tail).
    # Same escape rules as `parse` / `scan_interior`.
    private def self.splice_regions(bytes : Bytes) : Array({Int32, Int32})
      regions = [] of {Int32, Int32}
      n = bytes.size
      i = 0
      while i < n
        if !marker_at?(bytes, i)
          i = next_lead(bytes, i + 1)
        elsif marker_at?(bytes, i + 2)
          i += 4
        else
          s = scan_interior(bytes, i, n)
          regions << {i, s.next_i}
          i = s.next_i
        end
      end
      regions
    end

    # True when `raw` holds the two-byte UTF-8 encoding of `§`. A BYTE scan, so a buffer
    # carrying invalid UTF-8 is never walked as chars (`String#includes?('§')` would be, and
    # this is asked about captured request bytes). As precise as the char test: UTF-8 is
    # self-synchronizing and 0xC2 is a lead byte, never a continuation.
    def self.marker_bytes_in?(raw : Bytes) : Bool
      i = 0
      while at = raw.index(MARKER_BYTES[0], i) # memchr
        i = at + 1
        return true if raw[i]? == MARKER_BYTES[1]
      end
      false
    end

    # Wrap every query / cookie / urlencoded-or-JSON body VALUE in `§…§`. A no-op if
    # the text already contains any marker (don't double-mark).
    #
    # `only` names the parameters to mark (`--param`, MCP `params`); nil marks every one.
    def self.auto_mark(text : String, only : Set(String)? = nil) : String
      return text if text.includes?(MARKER)
      eol = eol_of(text)
      sep = eol + eol
      if bidx = text.index(sep)
        head = text[0, bidx]
        body = text[(bidx + sep.size)..]
      else
        head = text
        body = nil
      end
      hlines = head.split(eol).map_with_index do |line, idx|
        if idx == 0
          mark_query(line, only)
        elsif header?(line, "cookie")
          mark_cookie(line, only)
        else
          line
        end
      end
      out = hlines.join(eol)
      out = "#{out}#{sep}#{body && !body.empty? ? mark_body(head, body, only) : body}" if bidx
      out
    end

    # `auto_mark` for a WebSocket FRAME payload.
    #
    # A frame has no head — no request line to find a query string in, no `Cookie:` header to
    # split — so the head half of `auto_mark` has nothing to do here and the value-marking half
    # is the whole job. `mark_body` content-sniffs (a JSON document's scalars, an urlencoded
    # body's pair values, else nothing), which is the right answer for a frame:
    # `{"op":"§sub§"}` is what a WebSocket app's parameters actually look like.
    #
    # TEXT frames ONLY, and that guard is load-bearing rather than tidiness. `mark_body`'s
    # urlencoded sniff (`looks_urlencoded?`) asks for little more than an `=` and no newline,
    # which a BINARY frame satisfies by accident all the time — a protobuf or msgpack payload carrying
    # byte 0x3D and no 0x0A was split on `&`/`=` and marked, so `08 3d ff fe 01 02 26 77 3d 32`
    # came out as two bogus positions in the middle of a length-prefixed field. The bytes
    # survived (this layer is byte-oriented), but the sweep then replaced structural bytes the
    # operator never nominated. Opcode is the only thing that actually says "this is text".
    #
    # An empty `head` is passed deliberately: `mark_body` reads it only for `content-type`, and
    # a frame declares none — so the sniff falls through to the payload's own shape, which is
    # the only evidence there is.
    #
    # A no-op once any `§` is present, matching `auto_mark`'s own contract: the operator has
    # already said where the positions are.
    def self.auto_mark_payload(text : String, opcode : Int32 = 1) : String
      return text unless opcode == Gori::Proxy::WS::OP_TEXT
      return text if text.includes?(MARKER)
      mark_body("", text)
    end

    # Toggle a `§…§` marker around the token at char index `cursor`. Inside an
    # existing pair → strip it; on a word → wrap it; on a delimiter/space → unchanged
    # (a bare `§§` would parse as an escaped literal §, so empty positions aren't made
    # this way — use auto_mark or type the default between the markers).
    #
    # `chars` decides WHERE the marker goes; the returned text is spliced out of `text`
    # itself. See the BYTE-SAFETY note under `split_raw_interior` for why the two are not
    # the same thing.
    def self.mark_word(text : String, cursor : Int32) : String
      chars = text.chars
      n = chars.size
      cur = cursor.clamp(0, n)
      if span = enclosing_marker(chars, cur)
        a, b = span
        # Drop the whole marker: both `§` AND any `¦chain` (keep only the raw value),
        # else unmarking `§v¦b64§` would leave a stray `v¦b64`.
        value, _ = split_raw_interior(chars[(a + 1)...b])
        return "#{text[0, a]}#{text[a + 1, value.size]}#{text[(b + 1)..]}"
      end
      lo = cur
      while lo > 0 && word_char?(chars[lo - 1])
        lo -= 1
      end
      hi = cur
      while hi < n && word_char?(chars[hi])
        hi += 1
      end
      if lo == hi
        text # on a delimiter/space: no token to wrap (a bare §§ would parse as an escaped literal §, not a position)
      elsif chars[hi]? == MARKER
        text # flush against an escaped `§§`: `§5§§§` would parse as the one position `5§`
      else
        "#{text[0, lo]}#{MARKER}#{text[lo, hi - lo]}#{MARKER}#{text[hi..]}"
      end
    end

    # Wrap the chars `[from, to)` in one `§…§` marker, whatever they are: part of a token, or a
    # run across delimiters `mark_word` would never pick. A `§` or `¦` in the run is escaped, so
    # it stays a character of the value. nil when the result would not be exactly one more
    # position — an empty run, one that overlaps an existing marker or touches its `§`, or one
    # behind a `§` still waiting for its close. `live`: the text is already a template, so a
    # `§§` in the run is one escaped `§`, not two.
    def self.mark_span(text : String, from : Int32, to : Int32, *, live : Bool) : String?
      return nil unless 0 <= from < to <= text.size
      value = text[from, to - from]
      value = value.gsub("#{MARKER}#{MARKER}", MARKER.to_s) if live
      marked = "#{text[0, from]}#{wrap(value)}#{text[to..]}"
      spans = marked_spans(marked)
      mine = {from, marked.size - (text.size - to)}
      marked if spans.includes?(mine) && spans.size == marked_spans(text).size + 1
    end

    # The value the chars `[from, to)` of a template stand for, escapes folded. nil when the run
    # takes a marker's own syntax: a `§` delimiter, or its `¦chain`.
    def self.span_value(text : String, from : Int32, to : Int32) : String?
      return nil unless at = span_place(text, marked_spans(text), from, to)
      value = text[from, to - from].gsub("#{MARKER}#{MARKER}", MARKER.to_s)
      at.inside? ? value.gsub("#{CHAIN_SEP}#{CHAIN_SEP}", CHAIN_SEP.to_s) : value
    end

    # What to write over `[from, to)` so that the template sends `value` there: its inverse. nil
    # when that would move, open or close a marker.
    def self.span_with_value(text : String, from : Int32, to : Int32, value : String) : String?
      spans = marked_spans(text)
      return nil unless at = span_place(text, spans, from, to)
      piece = at.inside? ? escape_interior(value) : value.gsub(MARKER.to_s, "#{MARKER}#{MARKER}")
      moved = piece.size - (to - from)
      kept = spans.map { |(a, b)| {a >= to ? a + moved : a, b >= to ? b + moved : b} }
      piece if marked_spans("#{text[0, from]}#{piece}#{text[to..]}") == kept
    end

    private enum SpanPlace
      Inside
      Outside
    end

    private def self.span_place(text : String, spans : Array({Int32, Int32}), from : Int32, to : Int32) : SpanPlace?
      return SpanPlace::Outside unless span = spans.find { |(a, b)| from < b && to > a }
      a, b = span
      return nil unless a < from && to < b
      value, chain = split_raw_interior(text[a + 1, b - a - 2].chars)
      SpanPlace::Inside if chain.nil? || to <= a + 1 + value.size
    end

    # Strip every marker, leaving the defaults inline (back to the base request).
    # Chains are dropped too — `render(default_payloads)` emits only the defaults.
    def self.clear_markers(text : String) : String
      tmpl = parse(text)
      String.new(tmpl.render(tmpl.default_payloads))
    end

    # The Decoder-chain string of the `§…§` marker enclosing char index `cursor`, or
    # nil when the cursor isn't inside a closed marker. Seeds the chain-edit overlay.
    def self.chain_at(text : String, cursor : Int32,
                      spans : Array({Int32, Int32}) = marked_spans(text)) : String?
      idx = spans.index { |(a, b)| a <= cursor && cursor <= b }
      return nil unless idx
      parse(text).positions[idx]?.try(&.chain)
    end

    # The DEFAULT value (the `§value§` payload, unescaped) of the marker enclosing char
    # index `cursor`, or nil when the cursor isn't in a closed marker. Feeds the ^Y chain
    # overlay's transform preview (value → chain → output).
    def self.value_at(text : String, cursor : Int32) : String?
      idx = marked_spans(text).index { |(a, b)| a <= cursor && cursor <= b }
      return nil unless idx
      parse(text).positions[idx]?.try(&.default)
    end

    # Char index of the OPEN `§` of the marker enclosing `cursor`, or nil. The value region
    # [open, ¦) is untouched by a chain edit, so this is a stable, edit-safe anchor to
    # restore the caret to after the ^Y overlay rewrites the chain.
    def self.marker_start_at(text : String, cursor : Int32) : Int32?
      marked_spans(text).find { |(a, b)| a <= cursor && cursor <= b }.try(&.[0])
    end

    # Replace/insert/remove the chain of the marker enclosing `cursor`, returning the
    # new text (nil when the cursor isn't inside a marker). An empty `chain` removes
    # the `¦…` entirely. The raw default bytes are kept verbatim; the new chain has any
    # literal `§`/`¦` escaped so it round-trips through `parse`.
    def self.set_chain(text : String, cursor : Int32, chain : String) : String?
      chars = text.chars
      span = marked_spans(text).find { |(a, b)| a <= cursor && cursor <= b }
      return nil unless span
      a, b = span
      close = b - 1 # index of the closing §
      value, _ = split_raw_interior(chars[(a + 1)...close])
      clean = chain.strip
      # The value is spliced out of `text`, never rebuilt from its chars — see the
      # BYTE-SAFETY note under `split_raw_interior`. (`escape_interior` runs on the CHAIN,
      # which is a converter spec the operator typed, not captured bytes.)
      raw_value = text[a + 1, value.size]
      interior = clean.empty? ? raw_value : "#{raw_value}#{CHAIN_SEP}#{escape_interior(clean)}"
      "#{text[0, a + 1]}#{interior}#{text[close..]}"
    end

    # The closed `§…§` span `{a, b}` (b == closing-§ index + 1) whose STRUCTURE the
    # char at char-index `idx` belongs to — an opening/closing `§`, the `¦` value|chain
    # separator, or an escaped `§§`/`¦¦` delimiter half inside — or nil when `idx` isn't
    # such a char. Deleting any of these unbalances the marker (and exposes its concealed
    # `¦chain`), so the TUI editor guards a backspace/forward-delete of them behind a
    # confirm. A normal value byte, or a `§`/`¦` OUTSIDE every closed marker (e.g. an
    # escaped literal that folds to plain text), returns nil. `spans` defaults to a fresh
    # `marked_spans`; pass the view's cached one to skip a re-scan.
    def self.structural_marker_at(text : String, idx : Int32,
                                  spans : Array({Int32, Int32}) = marked_spans(text)) : {Int32, Int32}?
      return nil if idx < 0
      c = text[idx]?
      return nil unless c && delimiter?(c)
      spans.find { |(a, b)| a <= idx && idx < b } # b == close + 1, so this covers [a, close]
    end

    # Whether inserting `ch` at char-index `cursor` would drop a NEW `§`/`¦` into (or
    # flush against) an existing closed marker `[a, b]` — i.e. `a <= cursor <= b` — which a
    # plain insert would turn into a "marker in marker" / stray escape and unbalance the
    # structure. The editor escapes such a char (`§§`/`¦¦`) so it survives as a literal in
    # the value instead. Chars that can't be delimiters, and inserts in the open space
    # BETWEEN markers, return false (so typing a fresh `§…§` by hand still works). `spans`
    # defaults to a fresh scan; pass the cached one to skip it.
    def self.insert_breaks_marker?(text : String, cursor : Int32, ch : Char,
                                   spans : Array({Int32, Int32}) = marked_spans(text)) : Bool
      return false unless delimiter?(ch)
      spans.any? { |(a, b)| a <= cursor && cursor <= b }
    end

    # Whether `ch` can be a delimiter at all, so an editor asks the two questions above of a
    # typed `§`/`¦` only and joins no buffer for any other key.
    def self.delimiter?(ch : Char) : Bool
      ch == MARKER || ch == CHAIN_SEP
    end

    # Remove the closed marker at `span` (`{a, b}`: a = opening §, b-1 = closing §),
    # leaving ONLY its raw value — both `§` delimiters AND any `¦chain` are dropped
    # (mirrors `mark_word`'s unmark branch). Returns `{new_text, caret}` with the caret at
    # the char offset just past the freed value. Fed by the delimiter-delete confirm.
    def self.strip_marker(text : String, span : {Int32, Int32}) : {String, Int32}
      chars = text.chars
      a, b = span
      close = b - 1
      value, _ = split_raw_interior(chars[(a + 1)...close])
      # Spliced out of `text` — see the BYTE-SAFETY note under `split_raw_interior`.
      new_text = "#{text[0, a]}#{text[a + 1, value.size]}#{text[b..]}"
      {new_text, a + value.size}
    end

    # Per closed marker: {open, sep, close} char offsets — `open`/`close` index the two
    # `§`, and `sep` is the value|chain boundary `¦` (== `close` when there's no chain).
    # Lets the views tint the value and the (dimmer) chain separately; 1:1 with
    # `positions` / `marked_spans`.
    #
    # One walk with no `text.chars`: a view asks on every edit, of a buffer that can be a
    # megabyte and usually holds no `§` at all, which the byte gate settles first.
    def self.marker_regions(text : String) : Array({Int32, Int32, Int32})
      regions = [] of {Int32, Int32, Int32}
      return regions unless marker_bytes_in?(text.to_slice)
      open = sep = nil
      each_delimiter(text) do |c, at|
        if c == CHAIN_SEP
          sep ||= at if open
        elsif from = open
          regions << {from, sep || at, at}
          open = sep = nil
        else
          open = at
        end
      end
      regions
    end

    # Every `§`/`¦` that is not half of an escape, with its char index. `held` is one whose
    # meaning waits on the next char: doubled, both are literal text.
    private def self.each_delimiter(text : String, & : Char, Int32 ->) : Nil
      held = nil
      at = 0
      text.each_char do |c|
        if held && c == held
          held = nil
        else
          yield held, at - 1 if held
          held = delimiter?(c) ? c : nil
        end
        at += 1
      end
      yield held, at - 1 if held
    end

    # Split a marker's RAW interior chars at the first UNESCAPED `¦` into
    # {value, chain}. `§§` and `¦¦` are escapes (skip both), so an escaped `¦` isn't a
    # boundary. `chain` is nil when the marker carries no chain.
    #
    # BYTE SAFETY — read before touching a marking helper. Its callers use only the
    # `.size` of what comes back, never the chars themselves, and that is the rule the
    # whole marking layer follows: a `text.chars` array may decide WHERE a boundary is,
    # but the text handed back must be spliced out of the ORIGINAL String (`text[a, n]`,
    # which copies bytes), never rebuilt with `.join` — and never passed through
    # `String#gsub`, which walks chars just the same. Crystal's char iteration substitutes
    # U+FFFD for every byte that is not valid UTF-8, so a `chars.join` rebuild turns each
    # such byte into the THREE bytes of the replacement character. `parse`/`render` were
    # made byte-oriented for exactly this reason (see the header); `mark_word`,
    # `strip_marker` and `set_chain` were not, and ^K on a token in a captured binary
    # request rewrote the rest of that request — measured, on `x=1 bin=<ff fe 01 02>`:
    # `ff fe` came back as `ef bf bd ef bf bd`, +4 bytes under a Content-Length that then
    # resynced to the corruption. `auto_mark` below was always safe and is the model:
    # it slices the String, it does not walk it.
    private def self.split_raw_interior(interior : Array(Char)) : {Array(Char), Array(Char)?}
      i = 0
      n = interior.size
      while i < n
        c = interior[i]
        if (c == MARKER && interior[i + 1]? == MARKER) || (c == CHAIN_SEP && interior[i + 1]? == CHAIN_SEP)
          i += 2
          next
        elsif c == CHAIN_SEP
          return {interior[0, i], interior[(i + 1)..]}
        end
        i += 1
      end
      {interior, nil}
    end

    # Double every `§`/`¦` so `scan_interior` folds them back to literals. STRING needles on
    # purpose: `gsub(String, String)` with a multi-byte needle splices bytes, where the Char
    # overload walks chars and would turn a non-UTF-8 byte into U+FFFD.
    private def self.escape_interior(s : String) : String
      s.gsub(MARKER.to_s, "#{MARKER}#{MARKER}").gsub(CHAIN_SEP.to_s, "#{CHAIN_SEP}#{CHAIN_SEP}")
    end

    # `§value§` for an auto-marked value. The value is remote-chosen (a Set-Cookie echo, a
    # JSON field), so a bare `¦` in it must not become the value|chain split: `x¦exec:…`
    # wrapped raw is a Decoder chain that runs on the next send.
    private def self.wrap(value : String) : String
      "#{MARKER}#{escape_interior(value)}#{MARKER}"
    end

    private def self.eol_of(text : String) : String
      text.includes?("\r\n") ? "\r\n" : "\n"
    end

    private def self.header?(line : String, name : String) : Bool
      (colon = line.index(':')) && colon > 0 && line[0...colon].strip.downcase == name ? true : false
    end

    # The Host header of a hand-authored request, cleaned for echoing in a refusal. Never a
    # dial target: a header names no scheme, so a caller offers both rather than guess one.
    def self.host_header(text : String) : String?
      header_value(text.scrub, "host").try { |v| v.gsub(/[\x00-\x1f\x7f]/, "")[0, 80].presence }
    end

    private def self.header_value(head : String, name : String) : String?
      head.each_line do |raw|
        line = raw.chomp
        break if line.empty?
        next unless (colon = line.index(':')) && colon > 0
        return line[(colon + 1)..].strip if line[0...colon].strip.downcase == name
      end
      nil
    end

    # "GET /p?a=1&b=2 HTTP/1.1" → wrap the query values.
    private def self.mark_query(line : String, only : Set(String)? = nil) : String
      parts = line.split(' ')
      return line unless parts.size >= 2
      target = parts[1]
      qidx = target.index('?')
      return line unless qidx
      parts[1] = "#{target[0..qidx]}#{mark_pairs(target[(qidx + 1)..], '&', only)}"
      parts.join(' ')
    end

    # "Cookie: a=1; b=2" → wrap each cookie value.
    private def self.mark_cookie(line : String, only : Set(String)? = nil) : String
      colon = line.index(':')
      return line unless colon
      "#{line[0..colon]}#{mark_pairs(line[(colon + 1)..], ';', only)}"
    end

    # Wrap the value after `=` in each `sep`-separated pair (leading space preserved).
    # An EMPTY value (`a=`) is left unmarked: a bare `§§` parses as an escaped literal
    # § (injecting a stray byte and creating no position), so empty values can't be
    # auto-marked — wrap them by hand with an explicit default if you want to fuzz them.
    private def self.mark_pairs(s : String, sep : Char, only : Set(String)? = nil) : String
      s.split(sep).map do |pair|
        eq = pair.index('=')
        next pair unless eq && eq + 1 < pair.size && wanted?(only, pair[0...eq].strip)
        "#{pair[0..eq]}#{wrap(pair[(eq + 1)..])}"
      end.join(sep)
    end

    private def self.wanted?(only : Set(String)?, name : String) : Bool
      only.nil? || only.includes?(name)
    end

    # Not private: `auto_mark_payload` marks a WebSocket frame, which has a body and no head.
    protected def self.mark_body(head : String, body : String, only : Set(String)? = nil) : String
      ct = (header_value(head, "content-type") || "").downcase
      trimmed = body.strip
      if urlencoded_body?(head, body)
        mark_pairs(body, '&', only)
      elsif ct.includes?("json") || trimmed.starts_with?('{') || trimmed.starts_with?('[')
        mark_json(body, only)
      else
        body
      end
    end

    # Is this body an `application/x-www-form-urlencoded` one? ONE predicate, shared by
    # `mark_body` (which marks its values) and `form_body_range` (which decides they are
    # percent-encoded), so "auto-marked as a form value" and "encoded as a form value" can
    # never answer differently about the same body.
    #
    # A declared type decides. Only a body with none (or the `text/plain` a beacon sends) is
    # judged by its shape: every one-line XML document has an `=`, and reading one as a form
    # percent-encoded an XXE payload into text and marked half the document as one value.
    private def self.urlencoded_body?(head : String, body : String) : Bool
      type = (header_value(head, "content-type") || "").downcase
      return true if type.includes?("urlencoded")
      (type.empty? || type.starts_with?("text/plain")) && looks_urlencoded?(body)
    end

    # One line of `name=…` that does not open as a JSON or XML document.
    private def self.looks_urlencoded?(body : String) : Bool
      return false if body.includes?('\n') || !(eq = body.byte_index('='.ord))
      name = body.to_slice[0, eq]
      opener = name.find { |b| !AsciiBytes.whitespace?(b) }
      !opener.in?('{'.ord, '['.ord) && !name.includes?(LT) && !name.includes?(QUOTE)
    end

    private LT    = '<'.ord.to_u8
    private QUOTE = '"'.ord.to_u8

    # Wrap the scalar values of a JSON document's members: a string, a number, true/false/null.
    # Keys and array elements are left alone, and so is an EMPTY string value (`"k":""`), since
    # `§§` would parse as a literal § and inject a stray byte.
    #
    # One pass over the BYTES. A regex per kind of value, each starting again at every quote,
    # was quadratic in the escaped quotes of a string holding JSON or HTML (94 KB of it took
    # 1.8 s on the shared thread) and past PCRE2's stack it marked nothing without saying so.
    # This one also reads a body that is not valid UTF-8, whose other bytes stay as they are (P7).
    private def self.mark_json(body : String, only : Set(String)? = nil) : String
      bytes = body.to_slice
      marked = nil.as(String::Builder?)
      copied = 0
      at = 0
      while quote = bytes.index(QUOTE, at)
        key_end = json_string_end(bytes, quote) || break
        from, stop, at = json_member(bytes, key_end)
        next if from == stop || !wanted?(only, String.new(bytes[quote + 1, key_end - quote - 2]))
        io = marked ||= String::Builder.new(bytes.size + 64)
        io.write(bytes[copied, from - copied])
        io << wrap(String.new(bytes[from, stop - from]))
        copied = stop
      end
      return body unless marked
      marked.write(bytes[copied..])
      marked.to_s
    end

    # `json_scalar` for the value of the key that ends at `key_end`; empty when it has none.
    private def self.json_member(bytes : Bytes, key_end : Int32) : {Int32, Int32, Int32}
      none = {key_end, key_end, key_end}
      colon = skip_space(bytes, key_end)
      return none unless bytes[colon]? == ':'.ord
      json_scalar(bytes, skip_space(bytes, colon + 1)) || none
    end

    # {start, end, where to read on} of the scalar at `from`, a string without its quotes; nil for
    # a container and for a token that runs on into something else (`0x1F`, `1.2.3`, `nullable`):
    # leaving one unmarked beats a partial position. A number is the WHOLE RFC 8259 §6 token,
    # sign, fraction and exponent, since `§1§e5` sent every payload with a trailing `e5` (#1205).
    private def self.json_scalar(bytes : Bytes, from : Int32) : {Int32, Int32, Int32}?
      if bytes[from]? == QUOTE
        stop = json_string_end(bytes, from) || return nil
        return {from + 1, stop - 1, stop}
      end
      stop = json_number_end(bytes, from) || json_word_end(bytes, from) || return nil
      {from, stop, stop}
    end

    private def self.json_number_end(bytes : Bytes, from : Int32) : Int32?
      i = bytes[from]? == '-'.ord ? from + 1 : from
      i = digits_end(bytes, i) || return nil
      if bytes[i]? == '.'.ord
        i = digits_end(bytes, i + 1) || return nil
      end
      i = exponent_end(bytes, i) || return nil
      after = bytes[i]?
      after && (word_byte?(after) || after.in?('.'.ord, '+'.ord, '-'.ord)) ? nil : i
    end

    # The end of the exponent at `from`: `from` itself when there is none, nil for a broken one.
    private def self.exponent_end(bytes : Bytes, from : Int32) : Int32?
      return from unless bytes[from]?.in?('e'.ord, 'E'.ord)
      digits_end(bytes, bytes[from + 1]?.in?('+'.ord, '-'.ord) ? from + 2 : from + 1)
    end

    private def self.json_word_end(bytes : Bytes, from : Int32) : Int32?
      JSON_WORDS.each do |word|
        stop = from + word.size
        next unless stop <= bytes.size && AsciiBytes.at?(bytes, from, word)
        return stop unless (after = bytes[stop]?) && word_byte?(after)
      end
      nil
    end

    private JSON_WORDS = {"true".to_slice, "false".to_slice, "null".to_slice}

    # The end of the run of digits at `from`, or nil when there is none.
    private def self.digits_end(bytes : Bytes, from : Int32) : Int32?
      i = from
      while (b = bytes[i]?) && b.unsafe_chr.ascii_number?
        i += 1
      end
      i if i > from
    end

    # The offset past the closing quote of the string literal opening at `quote`.
    private def self.json_string_end(bytes : Bytes, quote : Int32) : Int32?
      i = quote + 1
      while i < bytes.size
        case bytes.unsafe_fetch(i)
        when QUOTE    then return i + 1
        when '\\'.ord then i += 2
        else               i += 1
        end
      end
      nil
    end

    private def self.skip_space(bytes : Bytes, from : Int32) : Int32
      i = from
      while (b = bytes[i]?) && AsciiBytes.whitespace?(b)
        i += 1
      end
      i
    end

    # A letter, a digit, `_` or a byte of a non-ASCII character.
    private def self.word_byte?(b : UInt8) : Bool
      b >= 0x80 || b == '_'.ord || b.unsafe_chr.ascii_alphanumeric?
    end

    # Where a literal `--mark` token also lands on the request's framing: the request line's
    # HTTP version and the Host header, the two places a value sweep corrupts the request.
    def self.framing_hits(text : String, token : String) : Array(String)
      hits = [] of String
      return hits if token.empty?
      line = text.each_line.first? || ""
      hits << "the HTTP version" if line.split(' ').last?.try(&.includes?(token)) && line.count(' ') >= 2
      hits << "the Host header" if header_value(text, "host").try(&.includes?(token))
      hits
    end

    private def self.word_char?(c : Char) : Bool
      !c.whitespace? && !"&=?;:/\"'{}[](),§¦".includes?(c)
    end

    # The {open, close} char indices of the marker pair enclosing `cursor`, else nil.
    # Ignores `§§` subtleties — fine for an interactive toggle.
    private def self.enclosing_marker(chars : Array(Char), cursor : Int32) : {Int32, Int32}?
      marks = [] of Int32
      chars.each_index { |i| marks << i if chars[i] == MARKER }
      k = 0
      while k + 1 < marks.size
        return {marks[k], marks[k + 1]} if marks[k] <= cursor && cursor <= marks[k + 1]
        k += 2
      end
      nil
    end
  end
end
