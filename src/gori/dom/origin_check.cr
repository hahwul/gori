require "../probe/passive/js_scan"

module Gori
  module Dom
    # What a `message` listener's own source does with the sender's origin.
    #
    # It reads the source and nothing else, so its answer is a lead and not a verdict: a handler
    # that hands the event to another function reads as `none seen`, and the check may be there.
    module OriginCheck
      NONE    = "none seen"
      UNKNOWN = "source hidden"

      private NATIVE = /\{\s*\[native code\]\s*\}\s*\z/
      # A loose test on the left, and the name the list shows for it. In order of how much a wrong
      # sender gets past: a substring or an unanchored regex admits `app.test.evil.test`.
      private CHECKS = [
        {/\.origin\s*\.\s*(indexOf|includes|search|match|startsWith|endsWith)\s*\(/, ->(m : Regex::MatchData) { "origin.#{m[1]}()" }},
        {/\.(?:test|exec)\s*\(\s*[\w$.]*\borigin\b/, ->(_m : Regex::MatchData) { "regex on origin" }},
        {/\.(includes|indexOf|has)\s*\(\s*[\w$.]*\borigin\b/, ->(_m : Regex::MatchData) { "origin in a list" }},
        {/(?:\.|\b)origin\s*([!=]==?)|([!=]==?)\s*[\w$]+(?:\.[\w$]+)*\.origin\b/, ->(m : Regex::MatchData) { "origin #{m[1]? || m[2]?}" }},
        {/\.source\s*[!=]==?|[!=]==?\s*[\w$]+\.source\b/, ->(_m : Regex::MatchData) { "source compared" }},
        {/\borigin\b/, ->(_m : Regex::MatchData) { "origin read" }},
      ]

      def self.classify(source : String) : String
        return UNKNOWN if source.blank? || source.matches?(NATIVE)
        code = Probe::Passive::JsScan.strip(source)
        CHECKS.each do |(pattern, name)|
          pattern.match(code).try { |m| return name.call(m) }
        end
        NONE
      end
    end
  end
end
