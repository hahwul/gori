require "./builder"

module Gori
  module Import
    module Urls
      def self.parse_file(path : String, prov : Provenance = Provenance.none, pace : Pace = Pace.new) : ParseResult
        now = Time.utc.to_unix * 1_000_000
        pairs = [] of Builder::FlowPair
        skips = Skips.new
        lineno = 0
        File.each_line(path) do |line|
          lineno += 1
          pace.tick
          url = line.lchop('\u{FEFF}').strip
          next if url.empty?
          next if url.starts_with?('#')
          # Skip (don't abort on) a line Builder can't turn into an http(s) request —
          # a non-http scheme (ftp://, mailto:, ws://, tel:) or a host-less URL raises.
          # These are common in scraped/exported lists; one used to discard the whole file.
          begin
            pairs << Builder.pending_request(now, url,
              source_surface: prov.surface, source_ref: prov.ref)
          rescue ex
            skips.add("line #{lineno}", ex)
          end
        end
        skips.result(pairs)
      end
    end
  end
end
