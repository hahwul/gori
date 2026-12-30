require "./rule"
require "./sent"

module Gori
  module Probe
    module Passive
      # A JPEG that still says where it was taken: its Exif data holds a latitude and a longitude. In a
      # photo that a user uploaded, that is their home as often as not. Low where the path speaks of
      # uploads or people, Info for any other picture, which may be the site's own.
      #
      # Read from the bytes, whoever asked for the picture.
      class ImageGpsMetadata < Rule
        def info : RuleInfo
          RuleInfo.new("image_gps_metadata", "GPS position in an image",
            "Flags a JPEG whose Exif data holds the place where it was taken.",
            Category::INFOLEAK)
        end

        class_getter personal : Regex { /upload|avatar|profile|user|member|attach|photo|picture|gallery|media|ugc|(?<![a-z])(?:posts?|reviews?|comments?|messages?|chats?|listings?)(?![a-z])/i }

        # Exif stands in front of the picture, in a segment of 64 KB at most.
        HEAD  = 64 * 1024
        EXIF  = "Exif\0\0".to_slice
        GPS   = 0x8825
        LIMIT =    256

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless ctx.response.try(&.status).in?(200, 206) && picture?(ctx.ct_low)
          return unless (bytes = ctx.body_start(HEAD)) && bytes.size > 32 && bytes[0] == 0xff && bytes[1] == 0xd8
          return unless (tiff = exif(bytes)) && (place = ImageGpsMetadata.position(tiff))
          low = ImageGpsMetadata.personal.matches?(Sent.path(ctx))
          acc << Detection.new("image_gps_metadata", Category::INFOLEAK, ctx.host, ctx.url,
            "Image tells where it was taken", low ? Store::Severity::Low : Store::Severity::Info, place, ctx.fid)
        end

        # Storage serves an upload that came without a type as bytes.
        private def picture?(type : String?) : Bool
          type.nil? || type.empty? || type.starts_with?("image/") || type.starts_with?("application/octet-stream") || type.starts_with?("binary/octet-stream")
        end

        # The TIFF data of the first Exif segment.
        private def exif(bytes : Bytes) : Bytes?
          at = 2
          while at + 4 <= bytes.size && bytes[at] == 0xff
            marker = bytes[at + 1]
            # The picture itself starts here.
            return if marker == 0xda || marker == 0xd9
            size = (bytes[at + 2].to_i << 8) | bytes[at + 3]
            return if size < 2
            from, stop = at + 4, {at + 2 + size, bytes.size}.min
            return bytes[from + EXIF.size, stop - from - EXIF.size] if marker == 0xe1 && stop - from > EXIF.size + 8 && bytes[from, EXIF.size] == EXIF
            at += 2 + size
          end
        end

        # `37.55N 126.97E`, to about a kilometre: enough to see that it is a place.
        def self.position(tiff : Bytes) : String?
          format = case tiff[0, 2]
                   when "II".to_slice then IO::ByteFormat::LittleEndian
                   when "MM".to_slice then IO::ByteFormat::BigEndian
                   else                    return
                   end
          reader = Reader.new(tiff, format)
          first = reader.u32(4) || return
          gps = reader.entry(first, GPS).try { |at| reader.u32(at + 8) } || return
          latitude = degrees(reader, gps, 2, 90) || return
          longitude = degrees(reader, gps, 4, 180) || return
          return if latitude == 0 && longitude == 0
          "#{latitude.round(2)}#{side(reader, gps, 1, "S") || "N"} #{longitude.round(2)}#{side(reader, gps, 3, "W") || "E"}"
        end

        # Degrees, minutes and seconds, three fractions.
        private def self.degrees(reader : Reader, gps : Int64, tag : Int32, most : Int32) : Float64?
          at = reader.entry(gps, tag).try { |entry| reader.u32(entry + 8) } || return
          total = 0.0
          {1.0, 60.0, 3600.0}.each_with_index do |part, i|
            above = reader.u32(at + 8 * i) || return
            below = reader.u32(at + 8 * i + 4) || return
            next if above == 0 && i > 0
            return if below == 0
            total += above / below / part
          end
          total if total <= most
        end

        private def self.side(reader : Reader, gps : Int64, tag : Int32, letter : String) : String?
          at = reader.entry(gps, tag) || return
          letter if reader.byte(at + 8) == letter.byte_at(0)
        end

        # Reads by offset, nil past the end: every offset comes from the file.
        private struct Reader
          def initialize(@bytes : Bytes, @format : IO::ByteFormat::LittleEndian.class | IO::ByteFormat::BigEndian.class)
          end

          def byte(at : Int64) : UInt8?
            @bytes[at] if at < @bytes.size
          end

          def u16(at : Int64) : Int32?
            @format.decode(UInt16, @bytes[at, 2]).to_i32 if at + 2 <= @bytes.size
          end

          def u32(at : Int64) : Int64?
            @format.decode(UInt32, @bytes[at, 4]).to_i64 if at + 4 <= @bytes.size
          end

          def u32(at : Int32) : Int64?
            u32(at.to_i64)
          end

          # Where the entry of `tag` starts in the directory at `at`.
          def entry(at : Int64, tag : Int32) : Int64?
            count = u16(at) || return
            {count, LIMIT}.min.times do |i|
              start = at + 2 + 12_i64 * i
              found = u16(start) || return
              return start if found == tag
            end
          end
        end
      end
    end
  end
end
