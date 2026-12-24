require "./engine"
require "./lane"

module Gori
  module Authorize
    # The flows of a run, several at a time and handed back in the order they were given.
    #
    # Each flow is one worker's from start to end, so its identities still go out one after another,
    # baseline first. Some go alone, after everything before them (`alone?`).
    module Sweep
      # Flows in flight. A browser opens six connections to a host.
      CONCURRENCY = 4
      # How far ahead of the oldest unfinished flow the others may get: their responses wait in
      # memory until it is done.
      WINDOW = CONCURRENCY * 2

      # A method that is not safe to repeat. And every flow while an identity's session may be
      # refreshed on its own: the login that renews a token can end the old one, which another
      # flow is about to send, and the 401 it gets would read as enforced.
      def self.alone?(detail : Store::FlowDetail, identities : Array(Identity)) : Bool
        !Passive::SAFE_METHODS.includes?(detail.row.method.upcase) ||
          identities.any? { |id| SessionRefresh.automatic?(id.name) }
      end

      # Runs `work` for each of `jobs` and yields what it answered: a value, nil for a flow a stop
      # cut short, or what it raised. Returns early when `stop` fires.
      def self.run(engine : Engine, jobs : Array(T), stop : Proc(Bool), alone : T -> Bool,
                   work : T, Lane -> Target?, & : T, (Target | Exception)? ->) : Nil forall T
        from = 0
        while from < jobs.size && !stop.call
          upto = from + 1
          unless alone.call(jobs[from])
            while upto < jobs.size && !alone.call(jobs[upto])
              upto += 1
            end
          end
          batch(engine, jobs[from...upto], stop, work) { |job, answer| yield job, answer }
          from = upto
        end
      end

      private def self.batch(engine : Engine, jobs : Array(T), stop : Proc(Bool),
                             work : T, Lane -> Target?, & : T, (Target | Exception)? ->) : Nil forall T
        answers = Array.new(jobs.size) { Channel((Target | Exception)?).new(1) }
        room = Channel(Nil).new(WINDOW)
        given_up = false
        halted = -> { given_up || stop.call }
        nxt = 0
        {CONCURRENCY, jobs.size}.min.times do
          spawn(name: "authorize-sweep") do
            lane = engine.lane
            begin
              loop do
                room.send(nil)
                i = nxt
                nxt += 1
                break if i >= jobs.size
                answers[i].send(halted.call ? nil : attempt(jobs[i], lane, work))
              end
            rescue Channel::ClosedError
              # the consumer is gone
            ensure
              lane.close
            end
          end
        end
        jobs.each_with_index do |job, i|
          answer = answers[i].receive
          room.receive
          yield job, answer
        end
      ensure
        given_up = true
        room.try(&.close)
      end

      private def self.attempt(job : T, lane : Lane, work : T, Lane -> Target?) : (Target | Exception)? forall T
        work.call(job, lane)
      rescue ex
        ex
      end
    end
  end
end
