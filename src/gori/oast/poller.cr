require "./types"
require "./http"
require "./session"
require "./provider"
require "./seen_window"

module Gori::Oast
  # One interruptible poll loop per listening session (mirrors Miner/Discover's stop idiom:
  # a state flag + a wake channel poked on stop so the pacing sleep cancels immediately).
  # New interactions and poll errors flow out on the shared `events` channel the controller
  # (or CLI/MCP) drains; the loop never touches Store/TUI.
  class Poller
    getter session : Session

    # Did the LAST poll reach the provider? "Nothing came back" and "the server refused us" are
    # the two states an out-of-band listener must never conflate (`Provider#poll` raises rather
    # than answering an empty batch for exactly that reason), and a CONSUMER needs the same
    # distinction: `last_poll_at` is a LIVENESS signal, not a "we tried" counter. The probe
    # out-of-band minter picks the most-recently-polled session to plant payloads against
    # (`Probe::OutOfBand::StoreMinter.pick_session`), so a listener whose endpoint 401s or 500s
    # on every tick used to keep winning that pick — and win it harder the longer it stayed
    # broken — while the callbacks arrived nowhere and the scan read clean. `gori run oast`
    # already stamps only for a poll that answered; this is what lets the tab do the same.
    #
    # TRUE until a poll actually fails: the session was registered (or resumed) a moment ago,
    # and that round trip succeeded.
    getter? answering : Bool = true

    # A poll is out, or what it brought is still being handed on.
    getter? busy : Bool = false

    # `seen` is what this session has already announced (`Sessions.seen_uids` for a resumed one):
    # a provider that keeps its log answers every poll with all of it.
    def initialize(@provider : Provider, @session : Session, @http : Http,
                   @interval : Time::Span, @events : Channel(Event),
                   @seen : SeenWindow(String) = SeenWindow(String).new)
      @wake = Channel(Nil).new(1)
    end

    def start : Nil
      spawn(name: "gori-oast-#{@session.id}") { run }
    end

    def stop : Nil
      @stopped = true
      poke
    end

    def running? : Bool
      !@stopped
    end

    private def run : Nil
      until @stopped
        poll_once
        break if @stopped
        select
        when @wake.receive
          # woken by stop → loop re-checks @stopped and exits
        when timeout(@interval)
        end
      end
    end

    private def poll_once : Nil
      @busy = true
      return unless interactions = poll_answering
      # Stopped meanwhile or not: the provider has handed these over, and may not again.
      @seen.fresh(interactions, &.unique_id).each do |interaction|
        @events.send(CallbackEvent.new(@session.id, interaction))
      end
    rescue
      # The FAN-OUT's own failure is not the PROVIDER's: it must not flip `answering?`, and it
      # must not take this fiber down with a backtrace onto the TUI's alternate screen.
      #
      # SILENT, and that is not an oversight — there is exactly one thing here that can raise.
      # `Interaction` and `CallbackEvent` are records, so the only reachable cause is
      # `@events.send` on a channel closed under a teardown — which is the channel an
      # `OastErrorEvent` would have to be reported on. A report attempt would raise again for
      # the same reason, so what looks like the honest branch is a swallowed second exception
      # dressed as diagnostics. A PROVIDER failure, which is the one an operator can act on, is
      # reported by `poll_answering` and never lands here.
    ensure
      @busy = false
    end

    # One poll, and the record of whether it was ANSWERED. Split from the fan-out above so
    # `answering?` reports the PROVIDER's verdict and nothing else — see its comment. nil means
    # the poll failed and the error is already on the event stream.
    private def poll_answering : Array(Interaction)?
      out = @provider.poll(@http, @session)
      @answering = true # an EMPTY batch is an answer
      out
    rescue ex
      @answering = false
      @events.send(OastErrorEvent.new(@session.id, ex.message || "poll error")) unless @stopped
      nil
    end

    private def poke : Nil
      select
      when @wake.send(nil)
      else
      end
    end
  end
end
