require "../pacing"
require "../repeater/engine"

module Gori
  module Authorize
    # How a run treats one origin that turns it away for a while or has stopped answering.
    #
    # A rate limit judges the client and not the identity. Four flows at once trip a small one, and
    # every answer after that is a 429, which decides nothing: the run was over in seconds and had to
    # be done again. So the origin's wait is waited out by every worker, and the request sent again.
    #
    # An origin that is down held each flow for a whole timeout. Once several different pages in a row
    # got no answer, the others are not asked until HOLD is over.
    class Patience
      include Gori::Pacing

      # How often one request is sent again.
      RESENDS = 2
      # Waits in a row that did not help. The origin means it: the rest is sent without waiting.
      FRUITLESS = 3
      # The same for one identity or one page, while the others are answered: a limit for whoever is
      # not signed in, or a page that is always busy.
      KEPT_OUT = 6
      # The wait when the answer names none. Doubled for each that did not help.
      PAUSE = 1.second

      # Pages in a row without an answer: more than are asked for at once (`Sweep`), so that a few slow
      # ones side by side are not enough. By path: one that holds every request open is a poll.
      SILENT_PAGES = 5
      HOLD         = 1.minute

      SILENT = "not sent: the host did not answer the last #{SILENT_PAGES} pages it was asked for"

      property stop : Proc(Bool)?

      def initialize(@timeout : Time::Span, @pause : Time::Span = PAUSE)
        @fruitless = 0
        # Which wait a send came after: several workers are told off at once, and that is one refusal.
        @window = 0
        # Waits since its last answer, by identity and by page.
        @kept_out = Hash(String, Int32).new(0)
        @silent = Set(String).new
        @held_until = nil.as(Time::Instant?)
        @answered_at = nil.as(Time::Instant?)
      end

      def stopped? : Bool
        @stop.try(&.call) || false
      end

      # Yields to send, again while the origin asks for a wait. nil when a stop ended one.
      # `again` is told of each request that is sent once more, `about` names the identity and the page.
      def send(repeatable : Bool, again : -> Nil, about : Enumerable(String) = [] of String, & : -> Repeater::Result) : Repeater::Result?
        resends = 0
        loop do
          return nil unless wait_backoff
          window = @window
          result = yield
          return result unless limited?(result, window, about) && repeatable && resends < RESENDS && worth_it?(about)
          resends += 1
          again.call
        end
      end

      # Is the origin taken for down? Asked again once HOLD is over.
      def silent? : Bool
        @held_until.try { |till| Time.instant < till } || false
      end

      # What the baseline's request for `path` came to.
      def heard(path : String, result : Repeater::Result) : Nil
        now = Time.instant
        answered = result.ok? || result.delivered? # a stream that stays open has answered too
        @answered_at = now if answered
        if answered || result.duration_us < @timeout.total_microseconds / 2
          @silent.clear
          @held_until = nil
        elsif @answered_at.try { |at| at > now - result.duration_us.microseconds }
          # Another page was answered while this one waited, so it is this page and not the origin.
        else
          @silent << path
          @held_until = now + HOLD if @silent.size >= SILENT_PAGES
        end
      end

      private def limited?(result : Repeater::Result, window : Int32, about : Enumerable(String)) : Bool
        unless result.rate_limited?
          answered(about) if result.ok?
          return false
        end
        if window == @window
          @window += 1
          @fruitless += 1
          about.each { |name| @kept_out[name] += 1 }
          pause = @pause * (1 << (@fruitless - 1).clamp(0, FRUITLESS))
          limited_wait(result, pause).try { |wait| back_off({wait, pause}.max) } if worth_it?(about)
        end
        true
      end

      private def answered(about : Enumerable(String)) : Nil
        @fruitless = 0
        about.each { |name| @kept_out.delete(name) }
      end

      private def worth_it?(about : Enumerable(String)) : Bool
        @fruitless <= FRUITLESS && about.none? { |name| @kept_out[name] > KEPT_OUT }
      end
    end
  end
end
