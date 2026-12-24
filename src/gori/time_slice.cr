module Gori
  # Keeps a loop over remote bytes from holding the only scheduler thread. A read suspends its
  # fiber only when the socket is empty, so a peer that sends tiny chunks or frames faster than
  # gori handles them let nothing else run: no other connection, no TUI, no Ctrl-C (P6).
  #
  # Call `tick` only where a read could suspend the fiber anyway. It then exposes no lock and no
  # half-updated state that the read did not already expose.
  module TimeSlice
    # What all the ticking loops TOGETHER may spend between two turns of everything else.
    BUDGET = 2.milliseconds

    # Units (reads or frames) a loop handles before `tick` may yield. It keeps the yield out of a
    # response a race or a timing pair is timing: two h2 bodies at the 8 MiB read cap are 1024
    # full frames.
    GRACE = 1024

    # One clock for every loop, and the budget split between the loops parked here: with a slice
    # of its own for each, N flooding connections would take N slices per turn of anything else.
    @@resumed = Time.instant
    @@parked = 0

    # Yield if the loops have used their budget. `units` is the caller's own running count, an
    # Int64 where nothing bounds the loop.
    def self.tick(units : Int, after : Int32 = GRACE) : Nil
      return if units <= after
      return if (Time.instant - @@resumed) * (@@parked + 1) < BUDGET
      @@parked += 1
      Fiber.yield
      @@parked -= 1
      @@resumed = Time.instant
    end
  end
end
