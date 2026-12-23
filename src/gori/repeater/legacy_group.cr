module Gori::Repeater
  # A saved session from before 2026-12-23 may hold SEVERAL requests, split on a lone `%%%`
  # line: the Repeater's old "send group" syntax. A group is now marked sub-tabs, so nothing
  # splits on that line any more. This recognizes such a session, so the TUI can offer to open
  # each request in a sub-tab of its own and the minimize paths can refuse to read it as one.
  module LegacyGroup
    SEP = "%%%"

    # METHOD target HTTP/x — what tells a second request from a body that holds a `%%%` line.
    REQUEST_LINE = /\A[!#$%&'*+.^_`|~0-9A-Za-z-]+[ \t]+\S.*[ \t]HTTP\/\d/

    # The requests `text` holds, each complete with its head terminator, or nil when it is one
    # request. A request line must follow a separator: a diff hunk or a delimiter in a body is
    # that body's own text. Bodies keep the line endings they were stored with.
    def self.split(text : String) : Array(String)?
      return nil unless text.includes?(SEP)
      chunks = [[] of String]
      text.each_line(chomp: false) do |line|
        separator?(line) ? (chunks << [] of String) : (chunks.last << line)
      end
      requests = chunks.compact_map { |lines| request(lines) }
      return nil if requests.size < 2 || requests.skip(1).none? { |r| request_line?(r) }
      requests
    end

    def self.group?(text : String) : Bool
      !split(text).nil?
    end

    # Not a bare `strip`: it also drops \v, \f and Unicode spaces.
    private def self.separator?(line : String) : Bool
      line.strip(" \t\r\n") == SEP
    end

    private def self.request_line?(request : String) : Bool
      line = request.each_line.first?
      !line.nil? && REQUEST_LINE.matches?(line.scrub)
    end

    # One request's text without the blank lines around it. The last newline belongs to the
    # separator, not to the body; a request with no body gets the blank line that ends its head.
    private def self.request(lines : Array(String)) : String?
      first = lines.index { |l| !l.strip.empty? }
      last = lines.rindex { |l| !l.strip.empty? }
      return nil unless first && last
      eol = lines[first].ends_with?("\r\n") ? "\r\n" : "\n"
      kept = lines[first..last]
      kept[-1] = kept[-1].chomp
      text = kept.join
      kept.any?(&.chomp.empty?) ? text : "#{text}#{eol}#{eol}"
    end
  end
end
