# How many threads mark the heap during a collection.
#
# bdwgc starts one per CPU, which is more than gori's heap of tens of MB can use. On a 14-core
# machine a fuzz run of 60 KB pages spent 0.94 s of CPU with the default and 0.44 s with four,
# and its pauses fell from 2.15 ms to 0.43 ms. A 317 MB heap still marks about as fast with four
# as with fourteen (8.6 ms against 7.4 ms, for half the CPU).
#
# Required by the entry point alone. It must be set before the collector starts, which is
# before any gori code runs, so the hook is `GC.init` itself. `GC_MARKERS` in the environment
# still wins.
{% unless flag?(:gc_none) || flag?(:wasm32) %}
  lib LibGC
    fun set_markers_count = GC_set_markers_count(count : LibC::UInt)
  end

  module GC
    # :nodoc:
    def self.init : Nil
      # Never more than the collector would have started on its own. The affinity mask first: a
      # container given two CPUs of 64 has two.
      cpus = Crystal::System.effective_cpu_count
      cpus = Crystal::System.cpu_count if cpus < 1
      LibGC.set_markers_count(4) if cpus > 4
      previous_def
    end
  end
{% end %}
