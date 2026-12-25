require "../plural"
require "../redact/headers"
require "./engine"
require "./identity"

module Gori
  module Authorize
    # The identities of a run that were only ever asked to sign in. The session one brings along may
    # be over: every row then reads `different`, and a run that never tested that user looks enforced.
    #
    # A hint, never a verdict. A site can send a user it knows to the sign-in page too.
    class SignedOut
      # Fewer than this is what one closed page looks like.
      MIN = 3

      def initialize(identities : Array(Identity))
        @asked = {} of String => Int32
        identities.each do |id|
          next if id.baseline?
          @asked[id.name] = 0 if id.set_headers.any? { |(name, value)| Redact.sensitive_header?(name) && !value.blank? }
        end
      end

      def add(target : Target) : Nil
        return if @asked.empty? || target.baseline_denied?
        target.compared.each do |trial|
          next if trial.verdict.error? || trial.summary.barrier || !(asked = @asked[trial.identity]?)
          trial.asked_to_sign_in? ? (@asked[trial.identity] = asked + 1) : @asked.delete(trial.identity)
        end
      end

      def names : Array(String)
        @asked.select { |_, asked| asked >= MIN }.keys
      end

      # For a summary; nil when there is none.
      def note : String?
        found = @asked.select { |_, asked| asked >= MIN }
        return nil if found.empty?
        found.join("; ") { |name, asked| "#{name} was asked to sign in on all #{Gori.plural(asked, "request")}" } +
          ": its session may have expired, and this run then says nothing about what that identity may read"
      end
    end
  end
end
