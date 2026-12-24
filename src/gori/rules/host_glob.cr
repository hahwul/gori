require "../host_pattern"

module Gori
  class Rules < Proxy::HeadRewriter
    # A rule's host glob in the form `Rules.host_matches?` compares, parsed once per distinct
    # glob. It is asked for every enabled rule on every head and body the proxy forwards, whether
    # or not the rule targets that host, and normalizing the glob again each time (plus, for a
    # `*`, rebuilding the regex source it was matched by) cost more than the rewrite did.
    struct HostGlob
      # Far past any rule list. A clear only costs re-parsing, so it is safe mid-message.
      CACHE_MAX = 512
      @@cache = {} of String => HostGlob

      def self.of(glob : String) : HostGlob
        @@cache[glob]? || begin
          @@cache.clear if @@cache.size >= CACHE_MAX
          @@cache[glob] = new(glob)
        end
      end

      @text : String
      @suffix : String
      # The literal runs between the `*`s, the first and last anchored; nil for a glob with none.
      @runs : Array(String)?

      def initialize(glob : String)
        @text = HostPattern.normalize(glob)
        @suffix = @text.starts_with?('.') ? @text : ".#{@text}"
        @runs = @text.includes?('*') ? @text.split('*') : nil
      end

      # `host` already through `HostPattern.normalize`, so a caller holding several rules against
      # one message normalizes it once.
      def matches?(host : String) : Bool
        if runs = @runs
          return wildcard_match?(runs, host)
        end
        # DNS LABEL boundaries, not a raw substring: see `Rules.host_matches?`.
        host == @text || host.ends_with?(@suffix)
      end

      # `*` is any run of characters on one line. A newline or an undecodable byte is never one:
      # an `:authority` is peer-controlled HPACK bytes, and a host holding either is not a name
      # the glob describes.
      private def wildcard_match?(runs : Array(String), host : String) : Bool
        first, last = runs.first, runs.last
        stop = host.bytesize - last.bytesize
        at = first.bytesize
        return false if at > stop || !host.starts_with?(first) || !host.ends_with?(last)
        return false if host.includes?('\n') || !host.valid_encoding?
        (1...runs.size - 1).each do |i|
          found = host.byte_index(runs[i], at)
          return false if found.nil? || found + runs[i].bytesize > stop
          at = found + runs[i].bytesize
        end
        true
      end
    end
  end
end
