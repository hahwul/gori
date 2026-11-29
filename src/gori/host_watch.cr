module Gori
  # How a headless capture learns that the program that started it is gone (`gori run capture
  # --parent-pid` / `--exit-on-stdin-close`).
  #
  # A host that is SIGKILLed or crashes never sends the SIGTERM a capture stops on, so without
  # this the capture outlived it: the listener stayed open, the capture lock stayed held, and the
  # status and ready files kept saying `listening: true` until the next flow broke the STDOUT pipe.
  # Both watches are opt-in, because a capture an operator runs in a shell must not stop when
  # the shell's STDIN does.
  #
  # Neither touches the data path. The parent watch is one `kill(pid, 0)` a second on its own
  # timer fiber; the STDIN watch is a fiber parked on a read that costs nothing until EOF.
  module HostWatch
    POLL_INTERVAL = 1.second

    # Whether `pid` is gone. `own_parent` says `pid` was this process's parent when the capture
    # started: then a changed parent pid also counts, because the kernel reparents the children
    # of a process the moment it dies, while `kill(pid, 0)` keeps answering for it until someone
    # reaps it. Windows does not reparent, so there it is the process query alone.
    def self.gone?(pid : Int64, own_parent : Bool) : Bool
      {% unless flag?(:win32) %}
        return true if own_parent && Process.ppid != pid
      {% end %}
      !Process.exists?(pid)
    rescue RuntimeError
      false # the query itself failed: not evidence that the process exited
    end

    # Whether `pid` is this process's parent, so `gone?` may also read a reparenting. Always
    # false on Windows, where nothing is reparented (and the parent lookup is a process scan).
    def self.own_parent?(pid : Int64) : Bool
      {% if flag?(:win32) %}
        false
      {% else %}
        Process.ppid == pid
      {% end %}
    end

    # Polls `gone` every `interval` on its own fiber and calls `on_gone` once when it says yes.
    # Closing the returned channel stops the watch. `gone` is injected for the spec.
    def self.watch_parent(pid : Int64, own_parent : Bool, interval : Time::Span = POLL_INTERVAL,
                          gone : Proc(Bool) = -> { gone?(pid, own_parent) },
                          &on_gone : -> Nil) : Channel(Nil)
      stop = Channel(Nil).new
      spawn(name: "gori-capture-parent-watch") do
        loop do
          select
          when stop.receive?
            break
          when timeout(interval)
            if gone.call
              on_gone.call
              break
            end
          end
        end
      end
      stop
    end

    # Reads `input` to EOF on its own fiber, discarding what arrives, and calls `on_close` once
    # it ends. A host keeps the write end of the capture's STDIN open; when the host dies the
    # kernel closes it, so this fires at once, with no polling. A read error is an end too.
    def self.watch_stdin(input : IO, &on_close : -> Nil) : Nil
      spawn(name: "gori-capture-stdin-watch") do
        buf = Bytes.new(4096)
        begin
          while input.read(buf) > 0
          end
        rescue IO::Error
        end
        on_close.call
      end
    end
  end
end
