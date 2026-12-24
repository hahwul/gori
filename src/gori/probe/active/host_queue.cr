require "../../host_overrides"
require "../../proxy/upstream"

module Gori
  module Probe
    module Active
      # Work waiting for its host. A host is worked on by one worker at a time, so it gets its
      # requests one after another however many hosts are probed at once, and a slow one keeps
      # nothing but its own worker. Among the free hosts, the oldest work goes first.
      #
      # Used by both schedulers, `Scan` and the live `Analyzer`.
      class HostQueue(T)
        # `limit` hosts at a time, asked at every turn: the live one follows the setting.
        def initialize(@capacity : Int32 = Int32::MAX, @per_host : Int32 = Int32::MAX, &@limit : -> Int32)
          @waiting = {} of String => Deque({Int64, T})
          @busy = Set(String).new
          @size = 0
          @order = 0_i64
          @idle = Deque(Channel(Nil)).new
          @settled = Channel(Nil).new(1)
          @closed = false
        end

        getter size : Int32
        getter? closed : Bool

        # What counts as one host: the machine that is dialled, as far as gori knows it. Its ports
        # share a turn, and so do the names a host override sends to one address.
        def self.host(name : String, overrides : Gori::HostOverrides?) : String
          pinned = Proxy::Upstream.override_address(name, overrides)
          address = pinned.try { |value| Gori::DialAddress.parse(value) }
          Gori::OverrideHost.key(address ? address.ip : name)
        end

        def full?(host : String) : Bool
          @size >= @capacity || (@waiting[host]?.try(&.size) || 0) >= @per_host
        end

        # False when there is no room for it.
        def push(host : String, work : T) : Bool
          return false if @closed || full?(host)
          (@waiting[host] ||= Deque({Int64, T}).new) << {@order += 1, work}
          @size += 1
          wake
          true
        end

        # The next work and its host, which stays taken until `release`. Waits for some: nil once
        # the queue is closed, or when `idle` ran out first.
        def take(idle : Time::Span? = nil) : {String, T}?
          deadline = idle.try { |span| Time.instant + span }
          until @closed
            if found = take_free
              wake # another host may be free as well
              return found
            end
            return unless wait(deadline)
          end
        end

        def release(host : String) : Nil
          @busy.delete(host)
          wake
          settle
        end

        # Wait until all of it was taken and released.
        def drain : Nil
          until @size.zero? && @busy.empty?
            @settled.receive
          end
        end

        # Drop what is waiting and send the workers home.
        def close : Nil
          @closed = true
          @waiting.clear
          @size = 0
          while waiter = @idle.shift?
            waiter.send(nil)
          end
          settle
        end

        private def take_free : {String, T}?
          return if @busy.size >= @limit.call
          host = nil
          oldest = Int64::MAX
          @waiting.each do |name, works|
            order = works.first[0]
            host, oldest = name, order if order < oldest && !@busy.includes?(name)
          end
          return unless host
          works = @waiting[host]
          work = works.shift[1]
          @waiting.delete(host) if works.empty?
          @size -= 1
          @busy << host
          {host, work}
        end

        private def wait(deadline : Time::Instant?) : Bool
          waiter = Channel(Nil).new(1) # buffered: waking it never blocks the waker
          @idle << waiter
          unless deadline
            waiter.receive
            return true
          end
          select
          when waiter.receive
            true
          when timeout({deadline - Time.instant, Time::Span.zero}.max)
            @idle.delete(waiter).nil? # woken at the same moment: look once more
          end
        end

        # The one that went idle last: it may still hold a connection to the host it left.
        private def wake : Nil
          @idle.pop?.try(&.send(nil)) unless @size.zero?
        end

        private def settle : Nil
          return unless @size.zero? && @busy.empty?
          select
          when @settled.send(nil)
          else # already told
          end
        end
      end
    end
  end
end
