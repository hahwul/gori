module Gori::Decoder
  enum StepState
    Ok      # ran, produced output
    Failed  # converter raised, or its output exceeded MAX_OUT
    Unknown # the token didn't resolve to a converter
    Skipped # an earlier step failed, so this one wasn't run
  end

  # The result of one chain step. `output` carries this step's intermediate bytes
  # (the Pipeline notebook draws every step's output); `error` carries the message
  # for a Failed/Unknown step.
  struct StepResult
    getter token : String         # the token exactly as typed
    getter converter : Converter? # resolved converter (nil when Unknown)
    getter state : StepState
    getter output : Bytes?
    getter error : String?
    # Whether `output` is all the step produced, not the start `ChainResult#trim` left of it.
    getter? whole : Bool

    def initialize(@token, @converter, @state, @output = nil, @error = nil, @whole = true)
    end

    # Whether running this step ran an external command: an `exec:` step, or a saved chain
    # holding one.
    def ran_command? : Bool
      (conv = @converter) ? conv.runs_commands? : Decoder.exec_step?(@token)
    end

    # This step holding no more than the first `keep` bytes of its output.
    def cut(keep : Int32) : StepResult
      bytes = @output
      return self unless bytes && bytes.size > keep
      StepResult.new(@token, @converter, @state, bytes[0, keep].dup, @error, whole: false)
    end

    def ok? : Bool
      @state.ok?
    end

    # Canonical converter name for display; falls back to the raw token (Unknown).
    def name : String
      @converter.try(&.name) || @token
    end
  end

  # The whole chain run: the input plus one StepResult per token.
  struct ChainResult
    getter input : Bytes
    getter steps : Array(StepResult)

    def initialize(@input, @steps)
    end

    # Final output: an empty chain is the identity (output == input); otherwise the
    # last step's output (nil when the last step didn't run/produce).
    def output : Bytes?
      @steps.empty? ? @input : @steps.last.output
    end

    def ok? : Bool
      @steps.all?(&.ok?)
    end

    # For a result that is kept, not read once: every step's output is held, `MAX_OUT` each at
    # worst. Past `budget` bytes of them, the steps before the last keep only their first `keep`
    # bytes. The input and the final output stay whole, and so does what a command printed:
    # `run(reuse:)` can work any other step out again, but not without forking for this one.
    def trim(budget : Int32, keep : Int32) : ChainResult
      last = @steps.size - 1
      held = 0_i64
      @steps.each_with_index { |s, i| held += s.output.try(&.size) || 0 if i < last }
      return self if held <= budget
      ChainResult.new(@input, @steps.map_with_index { |s, i| i < last && !s.ran_command? ? s.cut(keep) : s })
    end

    # The first non-Ok step (for the UI to highlight), or nil.
    def failed_at : Int32?
      @steps.index { |s| !s.ok? }
    end

    # Whether the chain stopped because a hook was WITHHELD (`Decoder.run(run_hooks: false)`)
    # rather than because anything failed. `output` is nil either way, so a surface reading only
    # that says "chain failed" about a step nobody ran — which tells the operator their own
    # command is broken. The withheld step is the only `Skipped` one carrying a reason; the ones
    # behind a stop do not (see `Chain.run`), so this cannot fire for a genuine failure.
    def held? : Bool
      return false unless i = failed_at
      step = @steps[i]?
      !!(step && step.state.skipped? && step.error)
    end
  end

  # Chain separators: '>', '|', ',' — all equivalent, left-to-right.
  SEPARATORS = /[>|,]/

  # NEVER raises, whatever bytes `spec` holds. The split is a PCRE2 regex, and PCRE2 refuses
  # an invalid-UTF-8 subject with a raw `ArgumentError` — which reached every caller that
  # documents itself as raise-free: `Decoder.run`, `Library.register_all` (and so
  # `Settings.load`, whose blanket rescue then factory-reset every section after `decoder`
  # over one hand-edited chain), `chain_runs_commands?` and the Fuzzer's pre-send gate, which
  # `Template.parse` feeds from raw bytes (a `§…¦chain§` marker over a binary region). Such a
  # spec is scrubbed first: its tokens were never going to resolve, and "unknown converter"
  # is the answer they deserve, not a backtrace.
  def self.parse_spec(spec : String) : Array(String)
    spec = spec.scrub unless spec.valid_encoding?
    spec.split(SEPARATORS).map(&.strip).reject(&.empty?)
  end

  # Run `input` through the parsed chain. NEVER raises: a converter raise becomes a
  # Failed StepResult and stops the pipeline; tokens after a stop are Skipped so the
  # notebook can still render their rows. An empty spec yields no steps (identity).
  #
  # `run_hooks: false` is for a caller that REDRAWS. An `exec:` step forks the operator's
  # command (#818), and the ^Q chain editor previews the chain from inside `render` — so with
  # hooks on, a chain the operator is still typing runs once per frame, on the UI fiber,
  # blocking it for up to `hooks.timeout_secs` each time, with a half-typed argv. That is the
  # same argument `Rules#transform_message` makes for the Rewriter's OUTPUT pane, one notch
  # louder because this preview is inside the draw call rather than beside it. Such a step is
  # withheld instead and the pane says so. The default is TRUE: every other caller — the
  # Decoder tab's keystroke recompute, `gori run decoder`, a Repeater/Fuzzer send — is an
  # operator asking for the chain to actually run.
  #
  # `reuse` is an earlier result over the SAME `input`, for a caller re-running a chain as it is
  # typed: the steps both chains open with are taken from it, so only what the edit changed
  # runs. That goes for an `exec:` step too. Its command is not forked again for every letter of
  # the step typed after it; a caller that wants it run afresh passes no `reuse`.
  def self.run(registry : Registry, input : Bytes, spec : String, max_out : Int32 = MAX_OUT,
               run_hooks : Bool = true, reuse : ChainResult? = nil) : ChainResult
    tokens = parse_spec(spec)
    steps = reuse ? kept_steps(registry, tokens, reuse) : Array(StepResult).new(tokens.size)
    current = steps.last?.try(&.output) || input
    stopped = false

    tokens.each(within: steps.size..) do |tok|
      if stopped
        steps << StepResult.new(tok, registry[tok]?, StepState::Skipped)
        next
      end
      # An `exec:` step is an EXTERNAL COMMAND, not a converter (#818) — checked before the
      # registry so a command whose argv happens to spell a converter name still runs as a
      # command. See `Decoder::EXEC_PREFIX`.
      if Decoder.exec_step?(tok)
        unless run_hooks
          steps << hook_withheld(tok, nil)
          stopped = true
          next
        end
        step = exec_step(tok, current, max_out)
        steps << step
        if step.ok?
          current = step.output || current
        else
          stopped = true
        end
        next
      end
      conv = registry[tok]?
      if conv.nil?
        steps << StepResult.new(tok, nil, StepState::Unknown, error: "unknown converter")
        stopped = true
        next
      end
      # A SAVED chain is callable BY NAME, so a library entry holding an `exec:` step spawns a
      # command with nothing in the token to say so — the same blindness `chain_runs_commands?`
      # exists for. Asked of the converter, which carries the answer for its FLATTENED spec.
      if !run_hooks && conv.runs_commands?
        steps << hook_withheld(tok, conv)
        stopped = true
        next
      end
      begin
        produced = conv.apply(current)
        if produced.size > max_out
          steps << StepResult.new(tok, conv, StepState::Failed, error: "output exceeds #{max_out} bytes")
          stopped = true
        else
          steps << StepResult.new(tok, conv, StepState::Ok, output: produced)
          current = produced
        end
      rescue ex : DecoderError
        steps << StepResult.new(tok, conv, StepState::Failed, error: ex.message)
        stopped = true
      rescue ex
        steps << StepResult.new(tok, conv, StepState::Failed, error: ex.message || "error")
        stopped = true
      end
    end

    ChainResult.new(input, steps)
  end

  # The leading steps of `reuse` that `tokens` would run again unchanged: the same token, still
  # resolving to the same converter (a library edit can give a saved name another meaning), and
  # finished. One that failed or was withheld is run again. They end on a step whose output is
  # still held whole, which is what the next one reads.
  private def self.kept_steps(registry : Registry, tokens : Array(String), reuse : ChainResult) : Array(StepResult)
    steps = Array(StepResult).new(tokens.size)
    reuse.steps.each_with_index do |step, i|
      break unless step.ok? && step.token == tokens[i]?
      break unless step.converter == (Decoder.exec_step?(step.token) ? nil : registry[step.token]?)
      steps << step
    end
    while (last = steps.last?) && !last.whole?
      steps.pop
    end
    steps
  end

  # The row a withheld hook leaves: `Skipped`, and STOPPING the chain rather than carrying the
  # untransformed value forward. A preview that ran `base64-decode > exec:./sign > json-pretty`
  # with the middle step silently passed through would draw a pretty-printed value and call it
  # the chain's output, which is not what the chain says. The reason travels in `error` so the
  # pane can print it on the row (`ChainOverlay#step_row`) instead of a bare "(skipped)".
  private def self.hook_withheld(token : String, conv : Converter?) : StepResult
    StepResult.new(token, conv, StepState::Skipped,
      error: "held — an exec: step runs a command")
  end

  # Run one `exec:` step: the running value goes to the command on stdin, its stdout becomes
  # the step's output.
  #
  # A FAILURE STOPS THE CHAIN, and that is the right disposition HERE even though the Rewriter's
  # `pipe` op passes the original bytes through instead. The two seams answer to different
  # halves of the same principle. The Rewriter sits on the proxy data path, where P6 says a
  # broken hook must never cost the operator a flow — so it degrades to the original octets and
  # writes a notice. The Decoder is an interactive workbench: nothing is in flight, the operator
  # is looking at the PIPELINE pane, and silently carrying the input forward as if the step had
  # run would hand them a value that is not what the chain says it is. A `Failed` row with the
  # reason in it is the honest answer, and it is the one every other converter failure already
  # gives.
  #
  # `max_out` is enforced on top of `ProcessHook::MAX_OUTPUT` because a caller may ask for less
  # (the chain's own per-step ceiling); the hook's cap is the memory bound, this is the chain's.
  private def self.exec_step(token : String, input : Bytes, max_out : Int32) : StepResult
    spec = Decoder.exec_spec(token) || ""
    parsed = ProcessHook.parse_argv(spec)
    return StepResult.new(token, nil, StepState::Failed, error: parsed) if parsed.is_a?(String)
    res = ProcessHook.run(parsed, input, Settings.hook_timeout_secs.seconds,
      {"GORI_HOOK" => "decoder"})
    if reason = res.failure
      return StepResult.new(token, nil, StepState::Failed, error: reason)
    end
    if res.stdout.size > max_out
      return StepResult.new(token, nil, StepState::Failed, error: "output exceeds #{max_out} bytes")
    end
    StepResult.new(token, nil, StepState::Ok, output: res.stdout)
  end
end
