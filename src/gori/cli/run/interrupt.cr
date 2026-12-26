require "../../hangup"

module Gori
  module CLI
    module Run
      # Ctrl-C during a long sweep, for every `gori run` subcommand that drives an engine.
      #
      # A raw SIGINT used to just kill the process, and for the three buffering subcommands
      # that meant total data loss: `gori run fuzz --format json` and `gori run mine --format
      # json` accumulate every row and print ONCE after the drain, so forty minutes of results
      # went to the garbage collector. `gori run discover` had this fixed (its `pending` rows
      # never reached the DB); fuzz, mine and sequence never got it. Same defect, three
      # surfaces — so it lives here now rather than being copied a fourth time.
      #
      # The trap body does the minimal safe thing only: a send into a buffered channel, the
      # same shape `Gori::App#install_signal_traps` uses. The actual stop runs on a fiber.
      # `stop` is expected to make the engine drain in-flight work and close its event channel
      # exactly like a normal finish, so the caller's `engine.run` returns on its own and
      # whatever flush/emit the normal path already does covers the interrupted path too —
      # no separate write from inside the trap or the watcher.
      #
      # A SECOND signal EXITS. Without that escalation the first Ctrl-C consumed the token, the
      # watcher fiber was gone, and `Signal::INT.trap` had permanently replaced the default
      # disposition — so every later Ctrl-C did nothing at all and the operator's only way out
      # of a slow stop (a `stop` bounded by in-flight retries against a dead origin) was SIGKILL
      # from another terminal. 130 is the conventional "terminated by SIGINT" status.
      #
      # `last_words` is what that second signal still owes: `exit` runs no `ensure`, so a run being
      # saved stayed `running` for ever, short of the rows its last batch held. It gets
      # `LAST_WORDS`. A database another process holds is waited for inside SQLite, where no timeout
      # of ours can fire, so what writes to one asks its store to `hurry` first.
      #
      # HUP is a stop like the other two (`Hangup`): a closed terminal took the same rows with it.
      #
      # Returns a proc reading the `interrupted` flag, so the caller can report the run as cut
      # short without threading a second value through its own signature.
      def self.install_interrupt_trap(fiber_name : String, notice : String,
                                      last_words : Proc(Nil)? = nil, &stop : -> Nil) : -> Bool
        interrupted = false
        seen = false
        shutdown = Channel(Nil).new(1)
        # Escalate on the SECOND signal inside the trap, not after `stop` returns. The
        # previous second `receive` sat behind `stop.call`, so a drain blocked on
        # in-flight retries never reached it; a third `send` then blocked inside the
        # trap (capacity-1 channel, `send` waits rather than raising) and INT/TERM
        # stayed trapped — SIGKILL was the only way out, the failure this helper's
        # header says it exists to close.
        escalate = -> {
          if seen
            # Every STDERR write here is `rescue nil`: with STDERR closed it raises, and the
            # stop or exit behind it never ran, so the process outlived INT and TERM.
            STDERR.puts "\ninterrupted again — exiting without finishing" rescue nil
            last_words.try { |words| Run.say_last_words(words) }
            exit @@interrupt_exit
          end
          seen = true
          select
          when shutdown.send(nil)
          else
          end
        }
        Signal::INT.trap { escalate.call }
        Signal::TERM.trap { escalate.call }
        # Never the second signal: a terminal that goes away says so once for the shell and once
        # for the kernel.
        Hangup.trap do
          next if seen
          @@interrupt_exit = 129
          escalate.call
        end
        spawn(name: fiber_name) do
          shutdown.receive
          interrupted = true
          STDERR.puts "\n#{notice}" rescue nil
          stop.call
        end
        -> { interrupted }
      end

      LAST_WORDS = 2.seconds

      # `words`, for as long as `LAST_WORDS`. On a fiber of its own: it may wait for a database.
      protected def self.say_last_words(words : Proc(Nil)) : Nil
        said = Channel(Nil).new(1)
        spawn(name: "interrupt-last-words") do
          words.call rescue nil
          said.send(nil)
        end
        select
        when said.receive
        when timeout(LAST_WORDS)
        end
      end

      # The status of a run cut short: 130, or 129 when the terminal went away, which is what the
      # signals' own default actions answer a script with.
      @@interrupt_exit = 130

      # The other half every interrupted stream needs: say how much survived, and exit
      # non-zero so a scripted `… || die` fires on a run that was cut short.
      #
      # Called BEFORE each subcommand's own "everything was refused" backstop, and that order
      # is load-bearing: a sweep stopped after zero results has not demonstrated that every
      # request failed, so falling through would print a diagnosis of the wrong cause. 130 is
      # the conventional status for "terminated by SIGINT".
      def self.report_interrupted(count : Int, noun : String, verb : String) : NoReturn
        STDERR.puts "interrupted — #{count} #{noun}#{count == 1 ? "" : "s"} #{verb}" rescue nil
        exit @@interrupt_exit
      end
    end
  end
end
