module Gori::Oast
  # How many provider interactions a listener remembers for dedup. A webhook.site page is 50,
  # so a provider that replays its whole buffer on every poll stays well inside it.
  DEDUP_WINDOW = 2000

  # The interactions a listener has already announced, bounded to the NEWEST `cap` keys — the
  # dedup every surface's poll loop runs before it records or prints a callback. A plain Set
  # grew one uid per callback for as long as a listener lived (an MCP server, a
  # `gori run oast listen` left running overnight). The cost of the bound is an interaction
  # OLDER than the window that a provider re-announces: it is shown again, never filed again —
  # `oast_callbacks`' UNIQUE(session_id, provider_uid) + INSERT OR IGNORE stays the durable
  # backstop.
  class SeenWindow(K)
    def initialize(@cap : Int32 = DEDUP_WINDOW)
      @seen = {} of K => Nil # insertion-ordered, so `shift` drops the oldest
    end

    # True the first time `key` is offered (it is remembered from then on); false for a key
    # already in the window. The oldest key leaves once the window is over `cap`.
    def add?(key : K) : Bool
      return false if @seen.has_key?(key)
      @seen[key] = nil
      @seen.shift if @seen.size > @cap
      true
    end

    # The items of one poll whose keys are new here, in order. A provider that keeps its log
    # answers every poll with all of it, and one longer than `cap` pushed its own head out with
    # its tail: every poll then announced the whole log again. So the last poll is always
    # remembered whole, and what leaves first is what it no longer held.
    def fresh(items : Array(T), & : T -> K) : Array(T) forall T
      out = items.select do |item|
        key = yield item
        known = @seen.has_key?(key)
        @seen.delete(key) if known
        @seen[key] = nil
        !known
      end
      keep = {@cap, items.size}.max
      while @seen.size > keep
        @seen.shift
      end
      out
    end

    def includes?(key : K) : Bool
      @seen.has_key?(key)
    end

    def size : Int32
      @seen.size
    end

    def clear : Nil
      @seen.clear
    end
  end
end
