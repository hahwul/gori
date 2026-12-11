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
  # Each watch runs on its own fiber. The parent watch polls once a second, and the STDIN
  # watch parks on a read until EOF.
  module HostWatch
    POLL_INTERVAL = 1.second

    # Opened during capture preflight and retained until shutdown. A Windows handle keeps the
    # identity of the original process even if its PID is reused.
    class Parent
      getter pid : Int64

      {% if flag?(:win32) %}
        @handle = LibC::HANDLE.null
      {% else %}
        getter? own_parent : Bool = false
      {% end %}

      def initialize(@pid : Int64)
        {% if flag?(:win32) %}
          @handle = open_process(@pid)
        {% else %}
          @own_parent = Process.ppid == @pid
        {% end %}
      end

      def gone? : Bool
        {% if flag?(:win32) %}
          @handle.null? || LibC.WaitForSingleObject(@handle, 0) == LibC::WAIT_OBJECT_0
        {% else %}
          # The kernel reparents children as soon as their parent dies. A PID probe can
          # still see the old parent until it is reaped.
          (@own_parent && Process.ppid != @pid) || !Process.exists?(@pid)
        {% end %}
      rescue RuntimeError
        false
      end

      def close : Nil
        {% if flag?(:win32) %}
          return if @handle.null?
          LibC.CloseHandle(@handle)
          @handle = LibC::HANDLE.null
        {% end %}
      end

      {% if flag?(:win32) %}
        private def open_process(pid : Int64) : LibC::HANDLE
          return LibC::HANDLE.null unless pid.in?(1..UInt32::MAX)
          handle = LibC.OpenProcess(LibC::SYNCHRONIZE, 0, pid.to_u32)
          if handle.null?
            error = WinError.value
            raise RuntimeError.from_os_error("OpenProcess", error) unless error == WinError::ERROR_INVALID_PARAMETER
          end
          handle
        end
      {% end %}
    end

    # Polls `gone` every `interval` on its own fiber and calls `on_gone` once when it says yes.
    # Closing the returned channel stops the watch. `gone` is injected for the spec.
    def self.watch_parent(parent : Parent, interval : Time::Span = POLL_INTERVAL,
                          gone : Proc(Bool) = -> { parent.gone? },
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
