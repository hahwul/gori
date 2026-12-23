require "../env"

module Gori::Repeater
  # What sets one request text apart from the one sent before it, in words short enough for a
  # list row: "method", "path", "version", a header's name, "body". A list of sends that shows
  # the request line alone reads the same for every cookie or body variant of one endpoint.
  module ChangedParts
    REQUEST_LINE = {"method", "path", "version"}

    # Empty when the two are the same bytes. A difference that is none of the named parts (the
    # order, case or spacing of the header lines) is "header lines".
    def self.of(before : String, after : String) : Array(String)
      return [] of String if before == after
      line_a, headers_a, body_a = split(before)
      line_b, headers_b, body_b = split(after)
      parts = REQUEST_LINE.each_with_index.compact_map { |(name, i)| name if line_a[i]? != line_b[i]? }.to_a
      names = headers_b.merge(headers_a) { |_, b, _| b }
      names.each { |key, (name, _)| parts << name if headers_a[key]?.try(&.[1]) != headers_b[key]?.try(&.[1]) }
      if body_a != body_b
        parts.reject! { |name| name.compare("content-length", case_insensitive: true).zero? }
        parts << "body"
      end
      parts << "header lines" if parts.empty?
      parts
    end

    # The request line's words, each header as {the name as written, its values in order}, and
    # the body. A field list (`:method: GET`) has no request line.
    private def self.split(text : String) : {Array(String), Hash(String, {String, Array(String)}), String}
      at, width = Env.head_body_separator(text.to_slice) || {text.bytesize, 0}
      lines = text.byte_slice(0, at).lines.map(&.rchop('\r'))
      first = lines.first?.try { |l| l unless l.starts_with?(':') }
      headers = {} of String => {String, Array(String)}
      lines.each_with_index do |line, i|
        next if first && i == 0
        name, _, value = line.lchop(':').partition(':')
        name = ":#{name}" if line.starts_with?(':')
        (headers[name.strip.downcase] ||= {name.strip, [] of String})[1] << value.strip
      end
      {first ? first.split(' ', 3) : [] of String, headers, text.byte_slice(at + width)}
    end
  end
end
