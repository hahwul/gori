module Gori::Steps
  # What happened to one step of one pass.
  enum Outcome
    Sent
    Skipped # the variant leaves it out
    Error   # it went out and no answer came back
    Blocked # gori refused to send it
    NotSent # the run ended before it

    def label : String
      to_s.underscore
    end

    # A name a newer gori wrote reads as "nothing to compare here", never as an answer.
    def self.from_label(text : String) : Outcome
      values.find { |o| o.label == text } || NotSent
    end
  end
end
