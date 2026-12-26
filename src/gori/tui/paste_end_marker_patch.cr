require "termisu"

# Termisu 0.9.0 owns marker probing, byte replay and PTY hangup recovery.
# Extend only the two cases where a truncated paste would leave the next
# paste without a PasteStart. Review this override when the lock changes.
class Termisu::Input::Parser
  PASTE_START_TAIL = "[200~".bytes

  # A paste cut before ESC has no probe to time out. Runner's stall guard
  # can abandon it while the parser is waiting for more input.
  def leave_paste! : Nil
    @in_paste = false
    @paste_deadline = nil
    @replay_paste_escape = false
    @fragment_deadline = nil
    @pending.clear
  end

  private def parse_paste_escape : Event::Any?
    replay = @replay_paste_escape
    event = previous_def
    # An interrupted PTY probe replays its ESC literally. Only inspect a
    # completed probe that upstream classified as pasted content.
    return event if replay || !event.is_a?(Event::Key) || !event.key.escape?

    # read_paste_end_tail already restored the bytes to @pending. A short
    # tail here means the deadline expired. Discard the partial marker so
    # it cannot combine with later input to form a hotkey.
    if @pending.size < PASTE_END_TAIL.size
      leave_paste!
      return Event::Key.new(Key::PasteEnd)
    end

    # A new start replaces a missing end. Runner closes the abandoned paste
    # on this event and applies its normal paste guard to the new one.
    return event unless PASTE_START_TAIL.each_with_index.all? { |byte, i| @pending[i] == byte }

    PASTE_START_TAIL.size.times { @pending.shift }
    Event::Key.new(Key::PasteStart)
  end
end

class Termisu
  def leave_paste! : Nil
    @input_parser.leave_paste!
  end
end
