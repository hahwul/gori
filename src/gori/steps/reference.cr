require "digest/sha256"
require "../plural"
require "./body_text"
require "./json_facts"
require "./shape"

module Gori::Steps
  # The normal run's answer to one step, and what a second normal run changed about it. A value
  # the two disagree on (an order id, a CSRF token) moves by itself, so a variant is not
  # reported for moving it again.
  class Reference
    # The longest value or line a change carries.
    MAX_VALUE = 400
    # Text kept before the first difference of two longer ones.
    LEAD = 40
    # Names of moving values kept. A list of new ids has one per row.
    MAX_UNSTEADY = 60
    # The key of the response code. A code is one of the two the normal run gave, or a change.
    STATUS = "HTTP status"

    getter unsteady = [] of String
    @facts : Hash(String, String)
    @again : Hash(String, String)?
    @text : String?
    @again_text : String?
    @json : JsonFacts?
    @json_again : JsonFacts?
    @lines : TextReference

    def initialize(@reply : Reply, @second : Reply? = nil)
      @facts = Reference.head_facts(@reply)
      @again = @second.try { |r| Reference.head_facts(r) }
      @text = BodyText.of(@reply.body)
      @again_text = @second.try { |r| BodyText.of(r.body) }
      @renamed = {} of String => Set(String)
      # Holders whose members come and go on every run, as the paths of those members begin:
      # `rows[`, `carts.`.
      @open = Set(String).new
      @inside = {} of String => Bool # `open?` per holder: the values of one list share it
      learn_facts(@facts, @again)
      mine = JsonFacts.parse(@text)
      again = JsonFacts.parse(@again_text)
      @json = mine.try { |doc| JsonFacts.new(doc) }
      learn_json(mine, again) if mine && again
      paired = mine && (again || @second.nil?)
      @lines = TextReference.new(units(@text), paired ? nil : @again_text.try { |t| units(t) })
      @unsteady << Gori.plural(@lines.moved, "body line") if @lines.moved > 0
      @unsteady << "body" if opaque_moves?
      @unsteady.uniq!
      return if @unsteady.size <= MAX_UNSTEADY
      more = @unsteady.size - MAX_UNSTEADY
      @unsteady = @unsteady.first(MAX_UNSTEADY) << "#{more} more"
    end

    def compare(other : Reply) : Comparison
      changes = [] of Change
      compare_facts(@facts, @again, Reference.head_facts(other), changes)
      text = BodyText.of(other.body)
      note =
        if (mine = @json) && (doc = JsonFacts.parse(text))
          compare_json(mine, JsonFacts.new(doc, @renamed), changes)
        elsif @text && text
          compare_text(text, changes)
        else
          compare_opaque(other, text, changes)
        end
      Comparison.new(changes, @unsteady, note)
    end

    # ── what is compared ──────────────────────────────────────────────────────

    # The parts of the head that say what happened. Not the rest: a date, a request id or a
    # server's cache header is different on every answer and means nothing here.
    def self.head_facts(r : Reply) : Hash(String, String)
      facts = {STATUS => r.status.try(&.to_s) || "none"}
      cookies = [] of String
      each_field(r.head) do |name, value|
        case name
        when "location"     then facts["Location"] = value
        when "content-type" then facts["Content-Type"] = value.split(';').first.strip.downcase
        when "grpc-status"  then facts["grpc-status"] = value
        when "set-cookie"   then cookies << value.split('=').first.strip
        end
      end
      facts["Set-Cookie"] = cookies.uniq!.join(", ") unless cookies.empty?
      facts
    end

    private def self.each_field(head : Bytes?, & : String, String ->) : Nil
      return unless head
      String.new(head).scrub.each_line.skip(1).each do |line|
        break if line.empty?
        colon = line.index(':') || next
        yield line[0, colon].strip.downcase, line[(colon + 1)..].strip
      end
    end

    private def units(text : String?) : Array(String)
      text ? BodyText.units(text) : [] of String
    end

    # A change as it is kept: two long values from shortly before the place they part.
    protected def self.change(key : String, was : String?, now : String?) : Change
      if was && now && {was.size, now.size}.max > MAX_VALUE
        at = first_difference(was, now) - LEAD
        was, now = "…#{was[at..]}", "…#{now[at..]}" if at > 0
      end
      Change.new(BodyText.legible(key), was.try { |v| shown(v) }, now.try { |v| shown(v) })
    end

    private def self.shown(value : String) : String
      BodyText.legible(value.size > MAX_VALUE ? "#{value[0, MAX_VALUE - 1]}…" : value)
    end

    private def self.first_difference(a : String, b : String) : Int32
      a.each_char.zip(b.each_char).index { |(x, y)| x != y } || {a.size, b.size}.min
    end

    # ── the comparison ────────────────────────────────────────────────────────

    private def compare_facts(mine : Hash(String, String), again : Hash(String, String)?,
                              theirs : Hash(String, String), changes : Array(Change)) : Nil
      mine.each do |key, was|
        now = theirs[key]?
        next if now == was || unsteady?(key, was, again, now)
        changes << Reference.change(key, was, now)
      end
      theirs.each do |key, now|
        next if mine.has_key?(key) || again.try(&.has_key?(key)) || open?(key)
        changes << Reference.change(key, nil, now)
      end
    end

    # Did the second normal run move `key` by itself, and is `now` another value of that kind?
    private def unsteady?(key : String, was : String, again : Hash(String, String)?, now : String?) : Bool
      return false unless again
      return true if open?(key)
      second = again[key]?
      return true if second == now || second.nil?
      return false if second == was || now.nil? || key.in?(STATUS, "grpc-status")
      return alike?(was, second, now) if key == "Location"
      return false unless Reference.kind(now).in?(Reference.kind(was), Reference.kind(second))
      # A number or a boolean has no shape to keep.
      !was.starts_with?('"') || alike?(was, second, now)
    end

    private def alike?(was : String, second : String, now : String) : Bool
      Shape.new(was, second).fits?(Shape.without_times(now))
    end

    # In a list or a map the two normal runs returned with different members, which cannot be
    # paired. Only its numbered members: an `error` where the ids were is a change.
    private def open?(key : String) : Bool
      return false if @open.empty?
      return true if @open.includes?("") && numbered?(key, 0)
      at = key.to_slice.rindex(&.in?(0x2e_u8, 0x5b_u8)) || return false # '.' or '['
      return true if numbered?(key, at + 1) && @open.includes?(key.byte_slice(0, at + 1))
      holder = key.byte_slice(0, at)
      known = @inside[holder]?
      known.nil? ? (@inside[holder] = open?(holder)) : known
    end

    # Does the step at byte `at` hold a digit?
    private def numbered?(key : String, at : Int32) : Bool
      key.to_slice[at..].each do |byte|
        c = byte.unsafe_chr
        return false if c.in?('.', '[', ']')
        return true if c.ascii_number? || c == '*'
      end
      false
    end

    protected def self.kind(raw : String) : Symbol
      case raw[0]?
      when '"'      then :string
      when 't', 'f' then :bool
      when 'n'      then :null
      when '[', '{' then :empty
      else               :number
      end
    end

    private def compare_json(mine : JsonFacts, theirs : JsonFacts, changes : Array(Change)) : String?
      return compare_facts(mine.values, @json_again.try(&.values), theirs.values, changes) unless mine.cut? || theirs.cut?
      # A value that one of them was not read far enough to have is not a change.
      both = theirs.values.select { |key, _| mine.values.has_key?(key) }
      compare_facts(mine.values.select { |key, _| both.has_key?(key) }, @json_again.try(&.values), both, changes)
      "the JSON is long; only its first #{JsonFacts::MAX_VALUES} values, at paths up to #{JsonFacts::MAX_PATH} bytes, were compared"
    end

    private def compare_text(text : String, changes : Array(Change)) : String?
      found, cut = @lines.changes(BodyText.units(text))
      found.each { |(was, now)| changes << Reference.change("", was.try(&.strip), now.try(&.strip)) }
      cut ? "the bodies are long; only their first #{Repeater::Diff::MAX_LINES} changed lines were compared" : nil
    end

    # A body that is not text on one side at least.
    private def compare_opaque(other : Reply, text : String?, changes : Array(Change)) : String?
      return if @reply.body == other.body
      what = "the body is binary or over #{BodyText::MAX // 1024} KB"
      if text.nil? && opaque_moves? && size_as_usual?(other)
        return "#{what} and changes on every run, so only its size was compared"
      end
      changes << Change.new("body", Reference.digest(@reply.body), Reference.digest(other.body))
      "#{what}, so it was compared as a whole"
    end

    private def opaque_moves? : Bool
      second = @second || return false
      (@text.nil? || @again_text.nil?) && second.body != @reply.body
    end

    private def size_as_usual?(other : Reply) : Bool
      least, most = {@reply.body, @second.try(&.body)}.minmax_of { |b| b.try(&.size) || 0 }
      least // 2 <= (other.body.try(&.size) || 0) <= most.to_i64 * 2
    end

    protected def self.digest(body : Bytes?) : String
      return "empty" if body.nil? || body.empty?
      "#{body.size} bytes, sha256 #{Digest::SHA256.hexdigest(body)[0, 12]}"
    end

    # ── what moves by itself ──────────────────────────────────────────────────

    private def learn_facts(mine : Hash(String, String), again : Hash(String, String)?) : Nil
      return unless again
      mine.each { |key, was| @unsteady << BodyText.legible(key) if !open?(key) && again[key]? != was }
      again.each_key { |key| @unsteady << BodyText.legible(key) unless open?(key) || mine.has_key?(key) }
    end

    # Members renamed on every run are found from the outside in: reading one as `*` pairs what
    # it holds, which can have such members of its own.
    RENAME_ROUNDS = 4

    private def learn_json(first : JSON::Any, second : JSON::Any) : Nil
      a, b = JsonFacts.new(first), JsonFacts.new(second)
      RENAME_ROUNDS.times do
        found = renamed_members(a, b)
        break if found.empty?
        @renamed.merge!(found)
        a, b = JsonFacts.new(first, @renamed), JsonFacts.new(second, @renamed)
      end
      (a.missing_from(b) + b.missing_from(a)).map(&.[0]).uniq!.each { |holder| learn_open(holder, a, b) }
      @json, @json_again = a, b
      learn_facts(a.values, b.values)
    end

    # Objects that hold `81` in one run and `82` in the other.
    private def renamed_members(a : JsonFacts, b : JsonFacts) : Hash(String, Set(String))
      gone = a.missing_from(b).group_by(&.[0])
      came = b.missing_from(a).group_by(&.[0])
      found = {} of String => Set(String)
      gone.each_key do |holder|
        next if !came.has_key?(holder) || @renamed.has_key?(holder) || a.list?(holder) || b.list?(holder)
        mine, theirs = a.names(holder).to_set, b.names(holder).to_set
        found[holder] = mine & theirs if ids?(mine ^ theirs)
      end
      found
    end

    # A list with another length, or a map from ids with one more in it.
    private def learn_open(holder : String, a : JsonFacts, b : JsonFacts) : Nil
      list = a.list?(holder) || b.list?(holder)
      return unless list || ids?(a.names(holder).to_set | b.names(holder).to_set)
      @unsteady << BodyText.legible(holder.presence || "$")
      @inside.clear
      @open << "#{holder.presence || "$"}["
      @open << (holder.empty? ? "" : "#{holder}.") unless list
    end

    private def ids?(names : Set(String)) : Bool
      names.all?(&.each_char.any?(&.ascii_number?))
    end
  end
end
