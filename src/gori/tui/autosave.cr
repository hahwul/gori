module Gori::Tui
  # When text being typed is due to be saved without a key, and whether the last try got
  # through. One per editor. The owner asks on every tick and does the writing itself.
  class Autosave
    # A pause this long saves. Short enough that a closed terminal costs a sentence, long
    # enough that a word being typed is not written letter by letter.
    IDLE = 2.seconds
    # Someone who never pauses is saved this often.
    MAX_WAIT = 15.seconds
    # Another process had the database. Doubles up to `MAX_WAIT`: a full disk refuses every
    # try, and each one is a line in gori.log.
    RETRY = 1.second

    enum Result
      Saved
      Busy
      # Another session changed the same text. Writing would cost one of the two versions, so
      # nothing more is tried until the operator has answered with a save of their own.
      Conflict
    end

    # The text is not in the project and typing on will not put it there: what `● unsaved`
    # says. A draft that is only waiting for its pause is not blocked.
    getter? blocked = false

    @revision : Int32?
    @edited_at : Time::Instant?
    @since : Time::Instant?
    @retry_at : Time::Instant?
    @retry_in : Time::Span = RETRY
    @held = false

    # `revision` moves with every edit and is nil when nothing is waiting to be saved. Yields
    # when a save is due. Returns whether `blocked?` changed, which is all there is to redraw.
    def tick(now : Time::Instant, revision : Int32?, & : -> Result) : Bool
      return clear if revision.nil?
      if revision != @revision
        @revision = revision
        @edited_at = now
        @since ||= now
      end
      return false if @held || !due?(now)
      case yield
      in .saved?
        clear
      in .busy?
        @retry_at = now + @retry_in
        @retry_in = {@retry_in * 2, MAX_WAIT}.min
        block
      in .conflict?
        hold
      end
    end

    # A save the operator asked for was refused over another session's text.
    def hold : Bool
      @held = true
      block
    end

    private def due?(now : Time::Instant) : Bool
      return false if (at = @retry_at) && now < at
      return true if (at = @since) && now - at >= MAX_WAIT
      (at = @edited_at) ? now - at >= IDLE : false
    end

    private def block : Bool
      was = @blocked
      @blocked = true
      !was
    end

    private def clear : Bool
      was = @blocked
      @revision = @edited_at = @since = @retry_at = nil
      @retry_in = RETRY
      @held = @blocked = false
      was
    end
  end
end
