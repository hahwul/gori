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

    # For `names`, on a target whose answer to the untouched request is `page`.
    def initialize(names : Enumerable(String), page : Bytes? = nil)
      instead = {} of String => String
      if page
        instead["json"] = "xml" if json?(page)
        instead["fr"] = "en" unless english?(page)
      end
      @pool = WORDS.keys.map { |value| instead[value]? || value }.uniq!
      @own = {} of String => String
      names.each do |name|
        LikelyValues.of(name).try { |value| @own[name] = instead[value]? || value }
      end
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

    private def english?(page : Bytes) : Bool
      head = String.new(page[0, {page.size, 4096}.min]).scrub
      lang = head.match(/<html\b[^>]{0,1024}?\blang\s{0,8}=\s{0,8}["']?([a-z]{2})/i)
      lang.nil? || lang[1].downcase == "en"
    end
  end

  # The values of a run, joined for a sentence.
  def self.spell_values(values : Array(String), joint : String = "and") : String
    spelled = values.map { |value| value == LikelyValues::TOKEN ? "one its name suggests (format=json)" : value }
    spelled.size < 2 ? spelled.join : "#{spelled[0...-1].join(", ")} #{joint} #{spelled.last}"
  end
end
