require "digest/crc32"
require "../../sitemap"
require "../../store"
require "../../media_type"
require "../../utf8"
require "../../proxy/codec/content_decode"
require "./recent"

module Gori
  module Probe
    module Active
      # Which captured paths are one surface. `/users/1/orders` and `/users/2/orders` are the same
      # handler, and a list page puts hundreds of them in History.
      module Route
        # Records of one route that are each probed: the first may hold too little for a payload to
        # change anything.
        SAMPLES = 2

        # No page to tell handlers apart by.
        REDIRECTS = {301, 302, 303, 307, 308}

        # How much of the page `skeleton` reads.
        READ = 64 * 1024

        # `path` with each segment that is an id (a number, a UUID, 12 or more hex digits, a date) as
        # its kind.
        def self.fold(path : String) : String
          path.split('/').join('/') do |seg|
            next "{n}" if !seg.empty? && seg.each_char.all?(&.ascii_number?)
            Sitemap.template_class(seg) || seg
          end
        end

        # The path in the key of a rule that tests what the handler does with a parameter. Two paths
        # share it when they differ only in ids AND were answered by the same kind of page: a number
        # also picks the handler (`/lab/1`, `/step/2`), and then the pages are not built alike.
        def self.key(detail : Store::FlowDetail, path : String) : String
          folded = fold(path)
          return path if folded == path || detail.row.status.in?(REDIRECTS)
          "#{folded}~#{skeleton(detail).to_s(16)}~#{Digest::CRC32.checksum(path) % SAMPLES}"
        end

        # What the captured page is made of, not what it holds: its status and type with the member
        # names of a JSON document, or the tags and classes of a markup one.
        def self.skeleton(detail : Store::FlowDetail) : UInt32
          body = detail.response_body || Bytes.empty
          type = detail.row.content_type.try(&.partition(';')[0].strip.downcase)
          SKELETONS.fetch({detail.row.status, type, body.to_unsafe, body.size}) do
            parts = Set{"#{detail.row.status}", "#{type}"}
            pattern = Gori::MediaType.json_document?(type) ? MEMBER : (Gori::MediaType.markup?(type) ? TAG : nil)
            collect(detail.response_head, body, pattern, parts) if pattern && !body.empty?
            Digest::CRC32.checksum(parts.to_a.sort!.join('\n'))
          end
        end

        private SKELETONS = Recent({Int32?, String?, Pointer(UInt8), Int32}, UInt32).new(4)

        private MEMBER = /"([^"\\\r\n]{1,64}+)"\s*+:/
        private TAG    = /<([a-z][a-z0-9-]*+)(?:\s++class\s*+=\s*+["']?+([^"'>]{1,200}+))?+/i

        private def self.collect(head : Bytes?, body : Bytes, pattern : Regex, parts : Set(String)) : Nil
          decoded, _ = Proxy::Codec::ContentDecode.decode(head, body, READ)
          bytes = decoded || body
          text = Utf8.text(bytes[0, {bytes.size, READ}.min])
          text.scan(pattern) do |m|
            parts << "#{m[1].downcase} #{m[2]?}".gsub(/\d++/, "")
          end
        end
      end
    end
  end
end
