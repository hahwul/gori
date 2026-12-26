require "../env"
require "../params"

module Gori::Miner
  # The one value a parameter's own name suggests: `format` waits for `json` and `role` for `admin`,
  # and neither does anything for a random value or a `1`. `Config#values` asks for it as `TOKEN`, and
  # a pass over it sends only the names that suggest something, each with its own.
  class LikelyValues
    TOKEN = "@likely"

    # A value has to differ from what an application takes when the parameter is missing, or it shows
    # nothing: page 2 and not 1, and `false` for what is on by itself. None is longer than a canary
    # (`Engine#value_bytes`).
    WORDS = {
      "json"       => %w[format fmt output contenttype datatype filetype mimetype responsetype],
      "csv"        => %w[export],
      "admin"      => %w[role roles usertype accounttype group privilege privileges permission permissions perm perms priv access scope user username uname login account userlevel accesslevel],
      "debug"      => %w[mode level loglevel],
      "dev"        => %w[env environment stage],
      "fr"         => %w[lang language languagecode locale lng hl culture],
      "FR"         => %w[country countrycode geo],
      "EUR"        => %w[currency],
      "UTC"        => %w[timezone tz],
      "dark"       => %w[theme skin],
      "desc"       => %w[order direction dir],
      "id"         => %w[sort sortby orderby fields field columns select projection],
      "2"          => %w[page pageindex pagenumber pagenum pageno version ver v rev revision step],
      "all"        => %w[status filter include expand embed show visibility],
      "full"       => %w[view detail details verbosity],
      "false"      => %w[cache cached active enabled visible validate validation verify check escape sanitize minify compress gzip secure ssl csrf xsrf captcha strict safe encrypt],
      "2020-01-01" => %w[date since until before after startdate enddate fromdate todate datefrom dateto],
      "/gq"        => %w[url uri redirect return returnto next continue goto dest destination forward],
      "127.0.0.1"  => %w[ip ipaddress addr xforwardedfor xcustomipauthorization],
      "http"       => %w[scheme xforwardedproto xforwardedscheme],
    }
    # `no_cache` waits for a `1`, and `group_by` for a column nobody can guess. What `as_user=admin`
    # or `delete_user=admin` does stays done.
    NOT = Set{"no", "not", "non", "skip", "disable", "disabled", "without", "bypass", "by",
              "as", "impersonate", "delete", "remove", "revoke", "ban", "block"}

    private BY_WORD = WORDS.each_with_object({} of String => String) { |(value, words), by| words.each { |word| by[word] = value } }
    # A number is a word of its own: the last one of `field1` says which, not what.
    private SPLIT = /[A-Z]+(?![a-z])|[A-Z]?[a-z]+|[0-9]+/

    # Names of what a page shows, and how: one of these takes a value the page's own links give it
    # (`?tab=reviews`). What another link does (`?add-to-cart=12`) is for the operator to ask for.
    VIEWS = Set{"tab", "panel", "pane", "section", "layout", "period", "range", "size", "limit", "category", "type", "topic"}
    # The values that are one guess of many: the page's own does better when its links have others.
    # `page=1` and `order=asc` there are what the page does anyway, and nobody links to `mode=debug`.
    GUESSES = Set{"json", "csv", "fr", "FR", "EUR", "UTC", "dark", "id", "all", "full"}

    # The values the page's own links have for names, and how often each (`PageNames.read`).
    alias Given = Hash(String, Hash(String, Int32))

    # Whether there is a value to try `name` with, by itself or by the links of the page.
    def self.any?(name : String, given : Given) : Bool
      !of(name).nil? || (VIEWS.includes?(name.downcase) && !linked(name, given).nil?)
    end

    # The value the links give `name` least often, the last of those: the others carry on what the page
    # shows already. Not one of `now`, which are what it is.
    def self.linked(name : String, given : Given, now : Enumerable(String) = [] of String) : String?
      return unless values = given[name]?
      others = values.keys.reject! { |value| value.bytesize > Canary::LEN || now.includes?(value.downcase) }
      others.reverse.min_by? { |value| values[value] }
    end

    # What `name` suggests: by all of its words, or by the last one, which says what it is
    # (`exportFormat`, `x-user-role`).
    def self.of(name : String) : String?
      return unless name.valid_encoding? # a wordlist's bytes are taken as they are
      words = name.scan(SPLIT).map(&.[0].downcase)
      BY_WORD[words.join]? || (BY_WORD[words.last]? unless words.empty? || words.any? { |word| NOT.includes?(word) })
    end

    # The values in turn, for the made-up names of a control: a page that reacts to one of them
    # wherever it stands does it there too.
    getter pool : Array(String)

    # For `names`, on a target whose answer to the untouched request is `page`, with `given` in its links.
    def initialize(names : Enumerable(String), page : Bytes? = nil, given : Given = Given.new)
      instead = {} of String => String
      now = [] of String
      if page
        if json?(page)
          instead["json"] = "xml"
          sort_key(page).try { |key| instead["id"] = key }
        end
        language = language_of(page)
        instead["fr"] = "en" unless language.nil? || language == "en"
        now << (instead["json"]? ? "json" : "html") << (language || "en")
      end
      @pool = WORDS.keys.map { |value| instead[value]? || value }.uniq!
      @own = {} of String => String
      names.each { |name| own_value(name, instead, given, now).try { |value| @own[name] = value } }
    end

    private def own_value(name : String, instead : Hash(String, String), given : Given, now : Array(String)) : String?
      unless usual = LikelyValues.of(name)
        return VIEWS.includes?(name.downcase) ? LikelyValues.linked(name, given) : nil
      end
      value = instead[usual]? || usual
      return value if !GUESSES.includes?(usual) || !(links = given[name]?) || links.has_key?(value)
      # The same in link after link is what the page shows, carried on (`?status=open&page=2`).
      return value if links.size == 1 && links.first_value > 1
      LikelyValues.linked(name, given, now) || value
    end

    # A field that the page's list is not in the order of: sorting by the one it is in changes nothing.
    # nil when `id` will do, or there is no list.
    private def sort_key(page : Bytes) : String?
      return if page.size > SORTED_MAX
      return unless rows = rows_of(JSON.parse(String.new(page)), 0)
      keys = rows[0].compact_map { |key, value| key if sorts?(key) && (value.as_s? || value.as_f?) }
      ["id", *keys].find do |key|
        texts, numbers = rows.compact_map(&.[key]?.try(&.as_s?)), rows.compact_map(&.[key]?.try(&.as_f?))
        (texts.size == rows.size && texts != texts.sort) || (numbers.size == rows.size && numbers != numbers.sort)
      end
    rescue JSON::ParseException
      nil
    end

    # The target chose it, and it goes out as a value: a name and nothing that means more in a header
    # line, or to the operator's own secrets.
    private def sorts?(key : String) : Bool
      key.bytesize <= Canary::LEN && Params.field_name?(key) && Env.token_names(key).empty?
    end

    SORTED_MAX = 256 * 1024

    # The first list of objects in `value`.
    private def rows_of(value : JSON::Any, depth : Int32) : Array(Hash(String, JSON::Any))?
      if list = value.as_a?
        rows = list.first(50).compact_map(&.as_h?)
        return rows if rows.size > 1
      end
      return if depth > 3
      (value.as_h?.try(&.values) || list || return).each do |inner|
        found = rows_of(inner, depth + 1)
        return found if found
      end
      nil
    end

    # What goes out with `name`, the `index`th of a request.
    def for(name : String, index : Int32) : String
      @own[name]? || @pool[index % @pool.size]
    end

    def of(name : String) : String?
      @own[name]?
    end

    # Send the made-up `like` with what `name` is sent with.
    def lend(like : String, name : String) : Nil
      of(name).try { |value| @own[like] = value }
    end

    # Where JSON is what comes anyway, asking for it changes nothing.
    private def json?(page : Bytes) : Bool
      first = page.find { |b| !b.unsafe_chr.ascii_whitespace? }
      first === '{' || first === '['
    end

    private def language_of(page : Bytes) : String?
      head = String.new(page[0, {page.size, 4096}.min]).scrub
      head.match(/<html\b[^>]{0,1024}?\blang\s{0,8}=\s{0,8}["']?([a-z]{2})/i).try(&.[1].downcase)
    end
  end

  # The values of a run, joined for a sentence.
  def self.spell_values(values : Array(String), joint : String = "and") : String
    spelled = values.map { |value| value == LikelyValues::TOKEN ? "one its name suggests (format=json)" : value }
    spelled.size < 2 ? spelled.join : "#{spelled[0...-1].join(", ")} #{joint} #{spelled.last}"
  end
end
