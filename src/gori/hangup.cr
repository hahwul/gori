module Gori
  # The signal of a closed terminal or a dropped SSH session. Its default action ends the
  # process on the spot, and with it whatever a run had not written down yet.
  module Hangup
    # Calls the block on HUP. Never when gori was started with HUP ignored: that is `nohup`, the
    # operator asking for a run that outlives the terminal, and a handler would undo it.
    # Windows has no HUP; a closed console window arrives there as TERM (`win32_signal.cr`).
    def self.trap(&block : Signal ->) : Nil
      handler = block # a macro branch cannot name the block itself
      {% unless flag?(:win32) %}
        Signal::HUP.trap(&handler) unless ignored?
      {% end %}
    end

    # Whether HUP does nothing to this process.
    def self.ignored? : Bool
      {% if flag?(:win32) %}
        true
      {% else %}
        now = uninitialized LibC::Sigaction
        return false unless LibC.sigaction(Signal::HUP.value, nil, pointerof(now)) == 0
        now.sa_sigaction.pointer == LibC::SIG_IGN.pointer
      {% end %}
    end
  end
end
