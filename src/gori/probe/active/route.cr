require "digest/crc32"
require "uri"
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

        # The directories of `path` in front of the first one that says which record and not what kind of
        # thing: an id, a date, a shard (`/media/3f/a1/`), and for a picture or a file any that mixes letters
        # with digits or has a title for a name (`/p/Xk29aQ/thumb.jpg`, `/products/red-desk-lamp/1.jpg`).
        def self.trunk(path : String, media : Bool = false) : Array(String)
          dirs = path.split('/', remove_empty: true)[0...-1]
          names = dirs.map { |dir| URI.decode(dir).downcase }
          cut = names.each_index.find { |i| names[i].valid_encoding? && names_record?(names, i, media) }
          dirs.first(cut || dirs.size)
        end

        private def self.names_record?(names : Array(String), i : Int32, media : Bool) : Bool
          name = names[i]
          return false if WORDS.includes?(name)
          return true if Sitemap.template_class(name)
          # `/ab/cd/`. Alone, two letters are a language, a country or an abbreviation.
          return name.size == 1 || !name.each_char.all?(&.ascii_letter?) || shard?(names[i + 1]?) if shard?(name)
          # At the top stands what kind of file it is: `/images2/`, `/bootstrap5/`.
          media && (i == 0 ? record?(name) && !NUMBERED.matches?(name) : record?(name) || name.count('-') >= 2)
        end

        private def self.shard?(name : String?) : Bool
          !name.nil? && name.valid_encoding? && SHARD.matches?(name) && !WORDS.includes?(name)
        end

        # A name with both letters and digits, but for a version (`v2`, `es2020`, `x86`).
        def self.record?(name : String) : Bool
          name.bytesize >= 5 && name.valid_encoding? && RECORD.matches?(name)
        end

        # The last segment of a path, for a key: `report17` and `report18` are one thing, `export2024` another, and
        # a name that is generated (`Xk29aQpw77`) could be any.
        def self.leaf(name : String) : String
          return fold(name) unless name.bytesize >= 8 && record?(name)
          name == name.downcase && NUMBERED.matches?(name) ? name.gsub(/\d+/, "{n}") : "*"
        end

        # A one-letter or short hex segment that spreads files over directories, or a number.
        private SHARD  = /\A(?:[0-9a-z]|[0-9a-f]{2,4}|(?=[a-f]*\d)[0-9a-f]{5,11}|\d+)\z/i
        private RECORD = /\A(?!v\d|es\d|x\d\d)(?=.*\d)(?=.*[a-z])/i
        # A word with a number or a version behind it, or one in it (`oauth2callback`).
        private NUMBERED = /\A[a-z]{2,}(?:[-_][a-z]+){0,4}(?:[-_.]?\d{1,4}(?:\.\d{1,4}){0,3}|\d[a-z]{3,})\z/i
        private WORDS    = Set{"css", "js", "2fa", "2d", "3d", "b2b", "b2c", "c2c", "404", "500", "cafe", "face", "feed"}

        # The path in the key of a rule that tests what the handler does with a parameter. Two paths
        # share it when they differ only in ids AND were answered by the same kind of page: a number
        # also picks the handler (`/lab/1`, `/step/2`), and then the pages are not built alike.
        #
        # A page with a title for a name (`/products/red-desk-lamp`) is one of many that one template draws: below a
        # CONTENT directory or a date any of them, elsewhere and with a query the ones that are built alike, and up to
        # HANDLERS of them. Elsewhere a short one is as likely the name of a handler (`/reports/sales-by-region`), and
        # to a request that writes any is (`/products/add-to-cart`).
        def self.key(detail : Store::FlowDetail, path : String) : String
          folded = fold(path)
          return path if detail.row.status.in?(REDIRECTS)
          titled(detail, path, folded) || (folded == path ? path : "#{folded}~#{skeleton(detail).to_s(16)}~#{sample(path)}")
        end

        private def self.titled(detail : Store::FlowDetail, path : String, folded : String) : String?
          return nil unless detail.row.method.in?("GET", "HEAD") && Gori::MediaType.html_document?(detail.row.content_type)
          dir, slash, name = folded.rpartition('/')
          dashes = name.count('-')
          content = CONTENT.includes?(dir.rpartition('/')[2].downcase) ? dashes >= 2 || WIKI.matches?(name) : dashes >= 2 && DATED.matches?(path)
          return "#{dir}#{slash}*~#{sample(path)}" if content && !detail.row.target.includes?('?')
          "#{dir}#{slash}*~#{skeleton(detail).to_s(16)}~#{Digest::CRC32.checksum(name) % HANDLERS}" if content || dashes >= LONG
        end

        # As many dashes as few handlers have in their names.
        LONG = 4

        private DATED = Utf8.tolerant(/\/(?:19|20)\d\d\/\d{1,2}\/(?:\d{1,2}\/)?[^\/]*\z/)

        # `/wiki/Red_Lamp`, and not `Special:Search`.
        private WIKI = Utf8.tolerant(/\A[A-Z0-9%(][^.:]*_/)

        # As many names as are kept apart where one may be a record's or a handler's.
        HANDLERS = 8

        # Directories of things that are written or sold, one page each.
        CONTENT = Set{"article", "articles", "blog", "blogs", "categories", "category", "collection", "collections", "docs",
                      "events", "guides", "item", "items", "jobs", "news", "p", "post", "posts", "product", "products",
                      "recipes", "stories", "story", "tag", "tags", "topics", "wiki"}

        # Parameters whose value picks the handler, as the path does elsewhere (`index.php?page=search`).
        ROUTING = Set{"action", "act", "do", "op", "task", "option", "view", "module", "mod", "controller", "route", "page"}

        # What sets two requests of one path apart by handler, for a key, out of their {name, value}: nothing for
        # most, and for an answer that says nothing, as that of a beacon. Not what the page is made of: 24 articles
        # of `?view=article` are 24 pages of one handler.
        def self.handler(detail : Store::FlowDetail, params : Enumerable({String, String})) : String?
          return nil if (detail.response_body.try(&.size) || 0) < 16
          names = params.select { |(name, value)| ROUTING.includes?(name.downcase) && handler?(value) }.map { |(_, value)| value.partition('/')[0] }.to_a
          "|#{Digest::CRC32.checksum(names.sort!.join('\n')) % HANDLERS}" unless names.empty?
        end

        # A name, and no number (`?page=2` is the same list), cursor, title or way to show a list. Of `product/search`
        # the first part is, as an address has many (`?page=products/lamp`).
        private def self.handler?(value : String) : Bool
          HANDLER.matches?(value) && value.count('-') < 2 && !DISPLAYS.includes?(value.downcase) && (!record?(value) || NUMBERED.matches?(value))
        end

        private HANDLER  = Utf8.tolerant(/\A[a-z][\w.\/-]{1,63}\z/i)
        private DISPLAYS = Set{"grid", "list", "table", "map", "compact", "card", "cards", "tile", "tiles", "gallery", "day", "week", "month",
                               "year", "all", "desktop", "mobile", "print"}

        # Which of the SAMPLES records of its route `path` stands for.
        def self.sample(path : String) : UInt32
          Digest::CRC32.checksum(path) % SAMPLES
        end

        # As many titles in front of an id as `titles` keeps apart.
        TITLES = 4

        # `fold` for a rule that asks about the segments themselves, with the title of a page as `*` too: a site
        # has one for each article (`/2024/05/17/my-first-post`). In front of an id it may be the name of a
        # handler as well (`/admin/sales-order-lines/17`), so some of those are asked about. An API has no
        # titles there.
        def self.titles(detail : Store::FlowDetail, path : String) : String
          folded = fold(path)
          return folded unless Gori::MediaType.html_document?(detail.row.content_type)
          segments = folded.split('/')
          last = segments.rindex { |segment| !segment.empty? }
          segments.map_with_index do |segment, i|
            next segment if segment.count('-') < 2
            i == last ? "*" : "*#{Digest::CRC32.checksum(segment) % TITLES}"
          end.join('/')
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
