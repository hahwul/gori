module Gori::Tui
  # The sub-tabs ^W closed in this window, newest last, for Reopen closed tab. In memory only: a
  # closed session's row is gone, so reopening one saves it as a new session, and leaving the
  # project drops the list with its controller.
  #
  # An entry holds how to put its tab back, not what the tab was: each tool's content differs,
  # and the shell only has to name an entry and pick it.
  class ClosedSubtabs
    LIMIT = 12
    BYTES = 32_i64 * 1024 * 1024

    # A class, so `reopen` finds the entry a picker named by identity.
    class Entry
      getter label : String
      getter bytes : Int64
      getter at : Time::Instant = Time.instant
      getter restore : Proc(Nil)

      def initialize(@label, @bytes, @restore)
      end
    end

    # What a strip holds besides its label once the tab is gone, summed: the request, the
    # response, a config.
    def self.size_of(*parts : (String | Bytes)?) : Int64
      parts.sum(0_i64) { |part| (part.try(&.bytesize) || 0).to_i64 }
    end

    @entries = [] of Entry

    # `restore` runs once at most. The newest entry stays whatever its size, because the card that
    # closed it said it would come back.
    def remember(label : String, bytes : Int64, &restore : -> Nil) : Nil
      @entries << Entry.new(label, bytes, restore)
      while @entries.size > 1 && (@entries.size > LIMIT || @entries.sum(&.bytes) > BYTES)
        @entries.shift
      end
    end

    # Newest first, the order a picker lists them in.
    def entries : Array(Entry)
      @entries.reverse
    end

    # Put `entry`'s tab back. False when it is no longer held.
    def reopen(entry : Entry) : Bool
      return false unless idx = @entries.index(&.same?(entry))
      @entries.delete_at(idx).restore.call
      true
    end
  end
end
