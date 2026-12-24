require "../fuzz/engine"

module Gori
  module Authorize
    # The connections one worker of a run keeps between flows.
    #
    # One set per IDENTITY, never shared: connection-oriented auth (NTLM, Negotiate) signs in the
    # connection and not the request, so a request without its credentials on somebody else's
    # connection would be answered as them. For the same reason a request that carries such a
    # credential gets a connection of its own (`Lane.reusable?`), and nothing else ever rides it.
    #
    # A lane belongs to one fiber: a backend counts its refusals, and `Round` reads the count
    # around each send.
    class Lane
      alias Key = {Fuzz::Origin, Bool, String?, String}

      # Past this many the oldest is closed. A selection that jumps between hosts keeps a few.
      MAX_BACKENDS = 16

      def initialize(@factory : Proc(Fuzz::Origin, Bool, String?, Fuzz::Backend))
        @backends = {} of Key => Fuzz::Backend
      end

      def backend(origin : Fuzz::Origin, http2 : Bool, sni : String?, identity : String) : Fuzz::Backend
        key = {origin, http2, sni, identity}
        if found = @backends.delete(key)
          return @backends[key] = found # used last, so evicted last
        end
        @backends.shift[1].close if @backends.size >= MAX_BACKENDS
        @backends[key] = @factory.call(origin, http2, sni)
      end

      def close : Nil
        @backends.each_value(&.close)
        @backends.clear
      end

      # A safe method only: an unsafe one that meets a connection the server just closed cannot be
      # sent again.
      def self.reusable?(method : String, request : Bytes) : Bool
        return false unless Passive::SAFE_METHODS.includes?(method)
        IO::Memory.new(request, false).each_line do |line|
          break if line.empty?
          name, _, value = line.partition(':')
          next unless name.strip.downcase.in?("authorization", "proxy-authorization")
          # No regex: these are captured bytes, and PCRE raises on what is not UTF-8.
          scheme = value.lstrip.downcase
          return false if scheme.starts_with?("ntlm") || scheme.starts_with?("negotiate")
        end
        true
      end
    end
  end
end
