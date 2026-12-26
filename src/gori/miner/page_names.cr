require "uri"
require "../discover/extract"
require "../env"
require "../params"
require "../utf8"

module Gori::Miner
  # The parameter names a page gives away: the ones it complains of (`Missing parameter: shipTo`), the
  # fields of its forms, the queries of its links, and the keys its scripts and its JSON use. No list
  # has an application's own names (`shipTo`, `order[ref]`), and one the page sends somewhere is the
  # best guess for the request that got it.
  #
  # The target chose these bytes, so only what is shaped like a name is taken, and `MAX` of them at
  # most: each is a parameter to send, or a request of its own where names are asked one by one.
  module PageNames
    MAX      = 200
    NAME_MAX =  64
    # How far a page is read.
    WINDOW = 1024 * 1024
    # Names that differ only in their digits (`qty_1` … `qty_500`): this many stand for the rest.
    ALIKE_MAX = 2
    # One that says it takes something away is not sent on a guess: `?delete=1` may well do it. What
    # was done before (`deleted`, `is_disabled`) only asks for it.
    # `drop`, `clear` and `reset` stand in other words (`preset`, `clearance`), so they count alone.
    TAKES_AWAY = /(?:delete|remove|destroy|erase|wipe|truncate|purge|cancel|revoke|terminate|invalidate|deactivate|disable|uninstall|unsubscribe|log(?:out|off)|sign(?:out|off)|shutdown)(?!(?:e?d|led|l?able)\z)|\A(?:drop|clear|reset|trash)(?:all)?\z/
    # The same in two words, as in `signOut`.
    TWO_WORDS = Set{"logout", "logoff", "signout", "signoff", "shutdown"}

    # Not a field: what it does to a JavaScript server is done to every request after it.
    POLLUTES = Set{"__proto__", "constructor", "prototype"}

    private WORDS = /[A-Z]+(?![a-z])|[A-Z]?[a-z]+/

    # The run of attributes in a form control's tag, commented-out ones included.
    private CONTROL = /<(?:input|select|textarea|button)\b((?:[^>"']++|"[^"]{0,2048}"|'[^']{0,2048}'){0,128})/i
    # A URL with a query: where it goes, and the query. It is looked for where a string or a link
    # opens, because in a minified script `a?b.c=1:0` and `a&&b=c` read just like one. A quote
    # behind a letter closes a string.
    private URL      = /(?:(?<![\w\/.\-"'`)\]])["'`]|\b(?:href|src|action)=(?=[\/.?]))([^\s"'`<>?&(),;]{0,256})[?&]([^\s"'`<>]{1,2048})/i
    private ABSOLUTE = /\A(?:[a-z][a-z0-9+.\-]{0,31}:|(?:\\?\/){2})/i
    private PAIR     = /(?:\A|&|\\u0026)(?:amp;|#0?38;)?([a-z_][\w.\-\[\]%]{0,63})=([\w.\-]{0,64}(?![^&#\\]))?/i
    # Where a script begins and ends.
    private SCRIPT = /<script\b[^>]{0,1024}>|<\/script\b/i
    # `params.get("ref")`, and the key of an object that is about to be sent, or was received.
    private GETTER = /(?:\.(?:get|getAll|has|set|append|query|param|input)|\bgetParameter)\(\s{0,8}["'`]([a-z_][\w.\[\]]{0,63})["'`]/i
    private KEY    = /[{,]\s{0,64}(?:"([a-z_]\w{2,63})"|'([a-z_]\w{2,63})'|([a-z_]\w{2,63}))\s{0,8}:/i

    # Prose is read this far, and gives this many names: it is about anything.
    PROSE     = 64 * 1024
    PROSE_MAX = 40

    private NAME  = /[a-z_](?:[\w.\-\[\]]{0,62}[\w\]])/i
    private QUOTE = /(?:\\{0,2}["'`]|\\{1,2}u00(?:22|27|60)|[\x{2018}\x{2019}\x{201c}\x{201d}]|&(?:quot|apos|[lr][sd]quo|#0?39|#x27|#34);)/i
    private KIND  = /(?:param(?:eter)?|field|argument|property|properties|attribute|variable|key|input|header|cookie)(?:s|\(s\))?/i
    private LACKS = /(?:required|missing|mandatory|blank|empty|null|invalid|unknown|undefined|(?:not )?(?:be|provided|present|specified|set|supplied|valid|given|allowed|found))/i
    # `parameter 'shipTo'`, `'shipTo' is required`, and `Missing parameters: shipTo, weight`.
    private QUOTED_AFTER  = /\b#{KIND}\b[\s:=]{0,3}#{QUOTE}(#{NAME})(?=#{QUOTE})/i
    private QUOTED_BEFORE = /#{QUOTE}(#{NAME})(?=#{QUOTE}(?:,?\s(?:[a-z]{1,12}|#{QUOTE}#{NAME}#{QUOTE})){0,5}?\s(?:#{LACKS}|#{KIND})\b)/i
    private LISTED        = /\b(?:missing|required|unknown|invalid|#{KIND})\b[^<>"'\n:{}]{0,60}:\s?((?:#{QUOTE}?#{NAME}#{QUOTE}?(?:,\s?|\s(?:and|or)\s)?){1,20})/i
    # The same without quotes: `the shipTo field is required`, `missing shipTo`, `shipTo must be set`.
    private OF_A_KIND = /\b(#{NAME})\s#{KIND}\s(?:is|are|was|must|cannot|can't|should|may)\b/i
    private BARE      = /(?:\b(?:missing|required|unknown|#{KIND})\s(?=(#{NAME}))|(["'>])?\b(#{NAME})\s(?:is|are|was|must|cannot|can't|should)\s(?:a\s)?#{LACKS}\b)/i
    # `{"loc":["query","shipTo"]}`: where a validator points.
    private POINTED     = /"(?:loc|path|param|parameter|field|property|pointer|argument|attribute|propertyPath)"\s{0,8}:\s{0,8}(\[[^\[\]]{0,256}\]|"[^"]{1,128}")/
    private COMPLAINS   = /"(?:errors?|detail|issues|violations|problems|messages?|msg)"\s{0,8}:/i
    private LOOKS_CODED = /_|[a-z][A-Z]|\[/
    private CODE_OPENS  = /<(?:script|(style))\b/i
    private SCRIPT_ENDS = /<\/script/i
    private STYLE_ENDS  = /<\/style/i
    # Words that stand where a name would.
    private PROSE_WORDS = Set{"the", "this", "that", "it", "is", "are", "was", "and", "or", "not", "of", "for", "to", "in", "on",
                              "with", "one", "all", "any", "some", "which", "there", "value", "values", "query", "body", "path",
                              "header", "headers", "cookie", "cookies", "field", "fields", "param", "params", "parameter",
                              "parameters", "argument", "property", "input", "request", "required", "missing", "invalid",
                              "unknown", "error", "string", "integer", "number", "boolean", "null", "undefined", "javascript"}

    # What a page names, the likeliest first, and the values its own links give some of them.
    record Read, names : Array(String), values : Hash(String, Hash(String, Int32))

    # What `body` names, the likeliest first. `hosts` are the target's: its own absolute URLs count.
    def self.of(body : Bytes, hosts : Array(String)) : Array(String)
      read(body, hosts).names
    end

    def self.read(body : Bytes, hosts : Array(String)) : Read
      names = Names.new
      take(body, hosts, names)
      Read.new(names.to_a, names.values)
    end

    private def self.take(body : Bytes, hosts : Array(String), names : Names) : Nil
      return if body[0, {body.size, 1024}.min].includes?(0_u8) # an image or an archive
      text = Utf8.text(body[0, {body.size, WINDOW}.min])
      complaints(text.byte_slice(0, PROSE).scrub, names)
      Fiber.yield
      json = body.size <= WINDOW ? Params.json_names(body) : [] of String
      json.each { |name| names.add(name) }
      controls(text, names)
      Fiber.yield # this may be a megabyte, on the fiber scheduler the proxy shares
      queries(text, hosts, names)
      return unless json.empty?
      # The short ones first: a long one is a library, and says nothing of this application.
      code = scripts(text).sort_by!(&.size)
      Fiber.yield
      code.each { |script| script.scan(GETTER) { |match| names.add(match[1]) } }
      code.each { |script| script.scan(KEY) { |match| names.add(match[1]? || match[2]? || match[3]) } }
    end

    # The page without its scripts and styles. One that is not closed takes the rest with it, so each
    # byte is looked at once.
    private def self.without_code(text : String) : String
      return text unless opened = text.match(CODE_OPENS)
      String.build do |io|
        at = 0
        while opened
          io << text.byte_slice(at, opened.byte_begin - at) << ' '
          break unless closed = (opened[1]? ? STYLE_ENDS : SCRIPT_ENDS).match_at_byte_index(text, opened.byte_end)
          at = closed.byte_end
          opened = CODE_OPENS.match_at_byte_index(text, at)
        end
        io << text.byte_slice(at) unless opened
      end
    end

    # The parameters a page says it lacks, or cannot use as they came.
    private def self.complaints(text : String, names : Names) : Nil
      text = without_code(text)
      said = [] of String
      {QUOTED_AFTER, QUOTED_BEFORE, OF_A_KIND}.each { |shape| text.scan(shape) { |match| said << match[1] } }
      text.scan(LISTED) { |match| match[1].scan(NAME) { |name| said << name[0] } }
      text.scan(BARE) do |match|
        name = match[1]? || match[3]
        # A word of a sentence, unless it is spelled like code or the sentence begins with it.
        said << name if match[2]? || name.matches?(LOOKS_CODED)
      end
      if text.matches?(COMPLAINS)
        text.scan(POINTED) { |match| pointed(match[1]).scan(NAME) { |name| said << name[0] } }
      end
      said.uniq!.reject! { |name| PROSE_WORDS.includes?(name.downcase) }
      said.first(PROSE_MAX).each { |name| names.add(name) }
    end

    # Of a path the end alone, and none of a file: `"path":"/api/items/5"` is where the request went.
    private def self.pointed(at : String) : String
      return at unless at.starts_with?("\"/")
      last = at.rpartition('/')[2]
      last.includes?('.') ? "" : last
    end

    private def self.controls(text : String, names : Names) : Nil
      text.scan(CONTROL) do |control|
        name = id = nil
        control[1].scan(Discover::Extract::TAG_ATTR) do |attribute|
          value = attribute[2]? || attribute[3]? || attribute[4]?
          case attribute[1].downcase
          when "name" then name ||= value
          when "id"   then id ||= value
          end
        end
        # A page that sends its fields with a script often gives them an id alone.
        (name || id).try { |found| names.add(found) }
      end
    end

    private def self.queries(text : String, hosts : Array(String), names : Names) : Nil
      own = /\A(?:https?:)?(?:\\?\/){2}(?:#{hosts.join('|') { |host| Regex.escape(host.includes?(':') ? "[#{host}]" : host) }})(?![\w.\-])/i
      text.scan(URL) do |url|
        # The query of another site is not this one's.
        next if url[1].matches?(ABSOLUTE) && !url[1].matches?(own)
        url[2].scan(PAIR) do |pair|
          name = decoded(pair[1])
          names.add(name)
          names.give(name, pair[2]?)
        end
      end
    end

    private def self.decoded(name : String) : String
      name.includes?('%') ? URI.decode(name) : name
    end

    # The scripts written into a page, or all of `text` when it is no markup: it is one itself.
    private def self.scripts(text : String) : Array(String)
      return [text] unless text.matches?(/\A[\s\x{FEFF}]{0,1024}</)
      found = [] of String
      from = nil.as(Int32?)
      text.scan(SCRIPT) do |tag|
        if start = from
          next unless tag[0].starts_with?("</")
          found << text.byte_slice(start, tag.byte_begin(0) - start)
          from = nil
        elsif !tag[0].starts_with?("</")
          from = tag.byte_end(0)
        end
      end
      from.try { |start| found << text.byte_slice(start) }
      found
    end

    # The names taken so far.
    private class Names
      getter to_a = [] of String
      # The values each has in the page's links, and how often.
      getter values = {} of String => Hash(String, Int32)
      @seen = Set(String).new
      @alike = Hash(String, Int32).new(0)

      def add(name : String) : Nil
        return if @to_a.size >= MAX || !usable?(name) || !@seen.add?(name)
        if name.each_char.any?(&.ascii_number?)
          return if (@alike[name.gsub(/\d+/, "0")] += 1) > ALIKE_MAX
        end
        @to_a << name
      end

      def give(name : String, value : String?) : Nil
        return if value.nil? || value.empty? || !@seen.includes?(name)
        return if takes_away?(value) || !Env.token_names(value).empty?
        given = @values[name] ||= Hash(String, Int32).new(0)
        given[value] += 1 if given.has_key?(value) || given.size < VALUES_MAX
      end

      private VALUES_MAX = 16

      # One letter is a minifier's variable, and the built-in list has those that are used. A token
      # (`$ENV.API_KEY`, whatever its prefix is set to) is how the operator writes a secret: a finding
      # of that name, sent on, would hand the secret to the target that named it.
      private def usable?(name : String) : Bool
        return false unless 2 <= name.bytesize <= NAME_MAX
        return false unless Params.field_name?(name.delete("[]")) && Env.token_names(name).empty?
        return false if name.split(/[.\[\]]/).any? { |part| POLLUTES.includes?(part) }
        !takes_away?(name)
      end

      private def takes_away?(text : String) : Bool
        words = text.scan(WORDS).map(&.[0].downcase)
        words.any?(&.matches?(TAKES_AWAY)) || words.each_cons(2).any? { |two| TWO_WORDS.includes?(two.join) }
      end
    end
  end
end
