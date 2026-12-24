require "wait_group"

module Gori::Miner
  # A piece of one worker's job, offered to the rest of the pool (`Engine#together`).
  #
  # A mine is latency-bound, so a worker that sends N independent requests one after another
  # costs N round trips however many workers sit idle beside it. It cannot spawn its own fibers
  # for them either: `concurrency` is a promise about requests in flight. So it queues the
  # pieces and an idle worker picks them up — and whatever nobody has STARTED when the owner
  # gets there, the owner runs itself.
  #
  # That take-back is what makes waiting for a piece safe: `finish` only ever waits for one that
  # is already running, so a pool whose every worker is finishing a job of its own (or a
  # dispatcher that stopped handing work out: a stop, the cap) cannot deadlock on the queue.
  class Assist
    getter? taken = false
    # What the piece raised. Kept for its owner: an exception on the fiber that merely ran it
    # would be charged to the wrong job.
    getter failure : Exception? = nil

    def initialize(&@job : ->)
      @done = WaitGroup.new(1)
    end

    # Run it unless somebody has.
    def run : Nil
      return if @taken
      @taken = true
      begin
        @job.call
      rescue ex
        @failure = ex
      ensure
        @done.done
      end
    end

    # Return once it has run, here if need be.
    def finish : Nil
      run
      @done.wait
    end
  end

  # The pieces of a bucket, sent while the control that decides whether the bucket showed a
  # signal at all is still out (`Engine#bet_on`). Nearly every control agrees with its bucket,
  # so waiting for it first spent a round trip per bisection level on a question whose answer
  # was already known.
  #
  # The VERDICT still waits: a piece's response is not looked at until the control is in
  # (`stands?`), so it is judged with everything that control taught the run, exactly as if it
  # had been sent afterwards. Only a piece of a lost bet is wasted.
  class Bet
    @stands : Bool? = nil

    def initialize
      @settled = WaitGroup.new(1)
    end

    # The first answer holds, so an `ensure` can settle what a raise left open.
    def settle(stands : Bool) : Nil
      return unless @stands.nil?
      @stands = stands
      @settled.done
    end

    # Already known to be lost: a piece still queued has nothing left to ask.
    def lost? : Bool
      @stands == false
    end

    # The verdict, waiting for the control if it is still out. The bucket that made the bet is
    # held by a running worker, which never waits for its own pieces.
    def stands? : Bool
      @settled.wait
      @stands == true
    end
  end
end
