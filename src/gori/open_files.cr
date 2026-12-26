{% unless flag?(:win32) %}
  lib LibC
    fun setrlimit(resource : Int, rlim : Rlimit*) : Int
  end
{% end %}

module Gori
  # How many files and sockets this process may hold open.
  module OpenFiles
    # Enough for the most connections one gori opens: a TUI's proxy beside a Fuzzer at its
    # concurrency ceiling. Under macOS's own cap for a process (`OPEN_MAX`).
    WANTED = 10_240

    # Raises the soft limit to `WANTED`, or to the hard limit when that is lower. A program
    # started by launchd gets 256, and a run of 300 connections then failed its first 300 sends
    # against a healthy target. Never lowers it; a refusal leaves it as it was.
    def self.raise_limit : Nil
      {% unless flag?(:win32) %}
        return unless LibC.getrlimit(LibC::RLIMIT_NOFILE, out limit) == 0
        wanted = {limit.rlim_max, typeof(limit.rlim_max).new(WANTED)}.min
        return if limit.rlim_cur >= wanted
        limit.rlim_cur = wanted
        LibC.setrlimit(LibC::RLIMIT_NOFILE, pointerof(limit))
      {% end %}
    end

    # Whether `ex` is the limit being reached, here (EMFILE) or on the whole machine (ENFILE).
    def self.exhausted?(ex : Exception) : Bool
      ex.is_a?(SystemError) && ex.os_error.in?(Errno::EMFILE, Errno::ENFILE, WinError::WSAEMFILE)
    end
  end
end
