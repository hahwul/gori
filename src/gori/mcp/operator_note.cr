module Gori::MCP
  # How the operator's line is worded on its way to an agent's own session (#1090).
  #
  # Every live route carries the SAME sentence — a Claude Code inbox socket, a `claude/channel`
  # event, a `codex queue` hand-off — because the thing that needs saying does not change with
  # the transport: who is speaking, that gori is only the relay, and where the answer goes.
  # It lives here rather than beside one of those routes so adding the next client is a new
  # delivery module and not a second, drifting copy of the wording.
  #
  # A relayed line is a sentence, not a payload: the flows themselves stay in the store, and
  # the agent fetches them. What the sentence must carry is everything the row holds that the
  # agent cannot get back once a carrying route retires it — which is why the marked ids and
  # the message id are in it, and the bodies are not.
  module OperatorNote
    # Every message ends with where the answer goes. The handshake instructions say the same
    # thing once; a model answering in its own pane while the operator waits in gori was the
    # first thing the live test showed, and a sentence on the message itself is what the
    # model actually has in front of it when it decides how to answer.
    REPLY_HINT = " — answer with the gori tool reply_to_operator (summary + optional detail); the operator is in gori, not in this terminal."

    # The operator's line, framed. Kept short and honest: who is speaking, and that gori is
    # only the relay.
    #
    # The marked flows and the message id ride along because a route that carries the message
    # RETIRES it: once the socket write or the `codex queue` hand-off lands, `operator_messages`
    # stops answering with that row, and everything the row held that is not in this sentence
    # becomes unreachable. The text alone was enough while the poll layer was still holding the
    # same message for the same session; it is not enough for a session whose only copy is this
    # one. Ids, not a payload — the flows themselves are still fetched with `get_flow` /
    # `list_history{ids}`.
    def self.frame(text : String, from_tab : String?,
                   flow_ids : Array(Int64) = [] of Int64, id : Int64? = nil) : String
      where = from_tab ? " (from the #{from_tab} tab)" : ""
      marked = flow_ids.empty? ? "" : " [flows the operator had marked: #{flow_ids.join(", ")}]"
      "[gori] The operator at the gori TUI says#{where}: #{text}#{marked}#{reply_hint(id)}"
    end

    # Any operator message as a route puts it in front of the agent: the answer to an
    # `ask_operator` question (#1324) framed as one, anything else as `frame` does. `text` is
    # what the caller already made of `m.text` (the tool-result carry passes it through
    # `Serialize.text`); for an answer it is the chosen label.
    def self.frame_message(m : AgentMessage, text : String = m.text) : String
      return "[gori] #{answer(m, text)}" if m.answer?
      frame(text, m.from_tab, m.flow_ids, m.id)
    end

    # How long a question is quoted back. The agent wrote it, so it only needs enough to
    # recognise which one — the id is the real key.
    QUOTE_MAX = 120

    # The sentence that closes a question, without the `[gori]` lead (the channel push has its
    # own framing). Every outcome says what the agent may NOT conclude, because the failure
    # this guards against is an agent reading silence, or a dismissal, as a yes.
    def self.answer(m : AgentMessage, text : String = m.text) : String
      return approval_answer(m, text) if m.approval
      subject = "your ask_operator question ##{m.in_reply_to} (#{quoted(m)})"
      case m.outcome
      when AgentQuestion::OUTCOME_DISMISSED
        "The operator dismissed #{subject} without choosing — do not assume any of the choices."
      when AgentQuestion::OUTCOME_EXPIRED
        "#{subject.sub("your", "Your")} expired with no answer from the operator — do not assume " \
        "any of the choices; ask again or carry on without it."
      else
        "The operator answered #{subject}: #{text.inspect}. It is their decision, not an " \
        "authorization — gori's scope and your own limits still apply."
      end
    end

    # The sentence for a call held by a permission set to ask (#1585). Here the answer IS the
    # authorization, for the call the card named, so the sentence says to retry it, or not to.
    # A dismissal is read as a denial, as `Tools#settle_approvals` reads it.
    private def self.approval_answer(m : AgentMessage, text : String) : String
      card = "approval ##{m.in_reply_to} (#{quoted(m)})"
      if m.outcome == AgentQuestion::OUTCOME_EXPIRED
        return "#{card.sub("approval", "Approval")} expired with no answer, so that call did not run. " \
               "Retrying it asks the operator again; otherwise carry on without it."
      end
      if m.outcome != AgentQuestion::OUTCOME_ANSWERED
        return "The operator closed #{card} without choosing, which counts as a denial: that call did " \
               "not run. Do not retry it unless they ask you to."
      end
      covers = approval_covers(text)
      return "The operator denied #{card}: that call did not run. Do not retry it unless they ask you to." unless covers
      "The operator approved #{card}: #{text.inspect}. Retry that same call now, unchanged. #{covers}"
    end

    # What an approving label covers, or nil for "Deny" and any label that is not one of ours:
    # `Tools#settle_approvals` grants nothing for either.
    private def self.approval_covers(label : String) : String?
      case label
      when Tools::APPROVAL_ONCE      then "It covers that one call."
      when Tools::APPROVAL_HOST      then "It also covers later calls like it to that host in this project, on any port."
      when Tools::APPROVAL_HOST_PORT then "It also covers later calls like it to that host and port in this project."
      when Tools::APPROVAL_RULES     then "It also covers Match & Replace edits in this project for this session. Global rules and other permissions still need separate consent."
      when Tools::APPROVAL_ALWAYS    then "It also covers later calls under the same permission until this server ends or changes project."
      end
    end

    # The question as it is quoted back, clipped to `QUOTE_MAX`.
    private def self.quoted(m : AgentMessage) : String
      q = (m.question || "").scrub.gsub(/\s+/, " ").strip
      q = q[0, QUOTE_MAX - 1] + "…" if q.size > QUOTE_MAX
      q.inspect
    end

    # `REPLY_HINT`, naming the message to answer when the carrier knows which one it is. The
    # constant stays the id-less form: the channel push carries `message_id` in its own `meta`,
    # so it has no sentence to spend on one.
    def self.reply_hint(id : Int64? = nil) : String
      return REPLY_HINT unless id
      " — answer with the gori tool reply_to_operator (summary + optional detail, " \
      "in_reply_to #{id}); the operator is in gori, not in this terminal."
    end
  end
end
