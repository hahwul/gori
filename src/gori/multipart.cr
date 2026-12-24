require "http"
require "mime/multipart"
require "./ascii_bytes"

module Gori
  # The parts of a multipart body, read as `MIME::Multipart.parse` reads them. That parser searches
  # the whole rest of the body again for every header line of a part, and any page can have the
  # browser send a part that is all header lines: 256 KiB of them stopped gori for 11 seconds each
  # time the flow was opened. Here every byte is passed over once.
  module Multipart
    # Bytes of one part's head. A real one is a few hundred.
    MAX_HEAD = 64 * 1024

    # Past this it is no boundary (RFC 2046 allows 70), only a long string to compare at each `-`.
    MAX_BOUNDARY = 1024

    # Yields each part's headers and content; the content points into `body`. Raises
    # `MIME::Multipart::Error` where the body stops being multipart. The parts before that were
    # yielded, and so was the one it was cut in.
    def self.each_part(body : Bytes, boundary : String, & : HTTP::Headers, Bytes ->) : Nil
      fail("the boundary is too long") if boundary.bytesize > MAX_BOUNDARY
      delimiter = "\r\n--#{boundary}".to_slice
      first = AsciiBytes.index(body, delimiter[2..]) || fail("no boundary")
      at = part_start(body, first + delimiter.size - 2) || fail("no parts")
      while at
        stop = AsciiBytes.index(body, delimiter, at)
        headers, head_size = read_head(body[at, (stop || body.size) - at])
        yield headers, body[at + head_size, (stop || body.size) - at - head_size]
        fail("the last part has no end") unless stop
        at = part_start(body, stop + delimiter.size)
      end
    end

    # Where the part after a boundary starts (`at` is just past the boundary), or nil when it was
    # the closing one.
    private def self.part_start(body : Bytes, at : Int32) : Int32?
      return nil if body[at, {2, body.size - at}.min] == "--".to_slice
      eol = AsciiBytes.index(body, "\r\n".to_slice, at) || fail("the body ends at a boundary")
      fail("a boundary has text after it") unless body[at, eol - at].all?(&.in?(0x20_u8, 0x09_u8))
      eol + 2
    end

    # A part's headers, and the size of its head with the blank line that ends it.
    private def self.read_head(part : Bytes) : {HTTP::Headers, Int32}
      headers = HTTP::Headers.new
      at = 0
      while at < part.size
        stop = part.index(0x0a_u8, at).try(&.+(1)) || part.size
        fail("a part's head is over #{MAX_HEAD} bytes") if stop > MAX_HEAD
        line = part[at, stop - at]
        at = stop
        break if line == "\r\n".to_slice
        headers.add(*HTTP.parse_header(String.new(line)))
      end
      {headers, at}
    end

    private def self.fail(why : String) : NoReturn
      raise MIME::Multipart::Error.new(why)
    end
  end
end
