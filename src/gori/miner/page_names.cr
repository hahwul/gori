require "uri"
require "../discover/extract"
require "../env"
require "../params"
require "../utf8"

module Gori::Miner
  # The parameter names a page gives away: the fields of its forms, the queries of its links, and
  # the keys its scripts and its JSON use. No list has an application's own names (`shipTo`,
  # `order[ref]`), and one the page sends somewhere is the best guess for the request that got it.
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
    private PAIR     = /(?:\A|&|\\u0026)(?:amp;|#0?38;)?([a-z_][\w.\-\[\]%]{0,63})=/i
    # Where a script begins and ends.
    private SCRIPT = /<script\b[^>]{0,1024}>|<\/script\b/i
    # `params.get("ref")`, and the key of an object that is about to be sent, or was received.
    private GETTER = /(?:\.(?:get|getAll|has|set|append|query|param|input)|\bgetParameter)\(\s{0,8}["'`]([a-z_][\w.\[\]]{0,63})["'`]/i
    private KEY    = /[{,]\s{0,64}(?:"([a-z_]\w{2,63})"|'([a-z_]\w{2,63})'|([a-z_]\w{2,63}))\s{0,8}:/i

    # What `body` names, the likeliest first. `hosts` are the target's: its own absolute URLs count.
    def self.of(body : Bytes, hosts : Array(String)) : Array(String)
      names = Names.new
      return names.to_a if body[0, {body.size, 1024}.min].includes?(0_u8) # an image or an archive
      text = Utf8.text(body[0, {body.size, WINDOW}.min])
      json = body.size <= WINDOW ? Params.json_names(body) : [] of String
      json.each { |name| names.add(name) }
      controls(text, names)
      Fiber.yield # this may be a megabyte, on the fiber scheduler the proxy shares
      queries(text, hosts, names)
      return names.to_a unless json.empty?
      # The short ones first: a long one is a library, and says nothing of this application.
      code = scripts(text).sort_by!(&.size)
      Fiber.yield
      code.each { |script| script.scan(GETTER) { |match| names.add(match[1]) } }
      code.each { |script| script.scan(KEY) { |match| names.add(match[1]? || match[2]? || match[3]) } }
      names.to_a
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
        url[2].scan(PAIR) { |pair| names.add(decoded(pair[1])) }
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
      @seen = Set(String).new
      @alike = Hash(String, Int32).new(0)

      def add(name : String) : Nil
        return if @to_a.size >= MAX || !usable?(name) || !@seen.add?(name)
        if name.each_char.any?(&.ascii_number?)
          return if (@alike[name.gsub(/\d+/, "0")] += 1) > ALIKE_MAX
        end
        @to_a << name
      end

      # One letter is a minifier's variable, and the built-in list has those that are used. A token
      # (`$ENV.API_KEY`, whatever its prefix is set to) is how the operator writes a secret: a finding
      # of that name, sent on, would hand the secret to the target that named it.
      private def usable?(name : String) : Bool
        return false unless 2 <= name.bytesize <= NAME_MAX
        return false unless Params.field_name?(name.delete("[]")) && Env.token_names(name).empty?
        return false if name.split(/[.\[\]]/).any? { |part| POLLUTES.includes?(part) }
        words = name.scan(WORDS).map(&.[0].downcase)
        words.none?(&.matches?(TAKES_AWAY)) && words.each_cons(2).none? { |two| TWO_WORDS.includes?(two.join) }
      end
    end
  end
end
