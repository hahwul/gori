require "digest/sha256"
require "json"
require "../entity"
require "../plural"
require "../raw_json"
require "../repeater/diff"

module Gori::Steps
  # One step's answer, reduced to what two runs of it are compared by. `body` is the DECODED
  # entity (`Entity.bytes`): a gzip'd body compressed twice need not give the same bytes.
  record Reply, status : Int32?, head : Bytes? = nil, body : Bytes? = nil do
    def self.wire(status : Int32?, head : Bytes?, body : Bytes?) : Reply
      new(status, head, Entity.bytes(head, body))
    end
  end

  # One thing that differs from the normal run. `key` names it (`HTTP status`, `Location`, a JSON
  # path), or is empty for a line of a text body. nil on one side means that side has none.
  record Change, key : String, was : String?, now : String? do
    def rows : Array({Char, String})
      rows = [] of {Char, String}
      was.try { |v| rows << {'-', labelled(v)} }
      now.try { |v| rows << {'+', labelled(v)} }
      rows
    end

    # `paid: true → false`, for a table cell or one line of output.
    def summary : String
      if (a = was) && (b = now)
        return "#{key}: #{a} → #{b}" unless key.empty?
        return "- #{a} + #{b}"
      end
      rows.map { |(sign, text)| "#{sign} #{text}" }.first? || ""
    end

    private def labelled(v : String) : String
      key.empty? ? v : "#{key}: #{v}"
    end
  end

  # What one answer changed against the normal run's. `unsteady` names what differed between the
  # two normal runs and was left out for it.
  record Comparison, changes : Array(Change), unsteady : Array(String) = [] of String, note : String? = nil do
    def same? : Bool
      changes.empty?
    end

    def summary : String
      return "" unless first = changes.first?
      more = changes.size - 1
      more > 0 ? "#{first.summary} (+#{more} more)" : first.summary
    end
  end

  # What a value that changes on every run looks like, learnt from two of them: the text both
  # have at the ends, and the kind of filler between. A third value of that shape says nothing
  # about the variant; `denied` where the two had `ord-81` and `ord-82` does.
  struct Shape
    # A date or a clock inside a value. Replaced before the ends are compared, or two answers a
    # second apart would fix the minute as part of the shape.
    TIME = /\d{4}-\d\d-\d\d(?:[T ]\d\d:\d\d(?::\d\d(?:\.\d+)?)?(?:Z|[+-]\d\d:?\d\d)?)?|(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun), \d\d (?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) \d{4} \d\d:\d\d:\d\d GMT|\b\d\d:\d\d:\d\d\b/

    @prefix : String
    @suffix : String
    @shortest : Int32
    @longest : Int32
    @digits : Bool
    @spaces : Bool

    def initialize(a : String, b : String)
      a = Shape.without_times(a)
      b = Shape.without_times(b)
      p = Shape.common_prefix(a, b)
      s = Shape.common_suffix(a, b, p)
      @prefix = a[0, p]
      @suffix = s == 0 ? "" : a[a.size - s, s]
      fillers = {a[p, a.size - p - s], b[p, b.size - p - s]}
      @shortest, @longest = fillers.minmax_of(&.size)
      @digits = fillers.all?(&.each_char.any?(&.ascii_number?))
      @spaces = fillers.any?(&.each_char.any?(&.whitespace?))
    end

    def fits?(v : String) : Bool
      v = Shape.without_times(v)
      return false if v.size < @prefix.size + @suffix.size
      return false unless v.starts_with?(@prefix) && v.ends_with?(@suffix)
      filler = v[@prefix.size, v.size - @prefix.size - @suffix.size]
      return false unless @shortest // 2 <= filler.size <= @longest * 2
      return false if @digits && filler.each_char.none?(&.ascii_number?)
      @spaces || filler.each_char.none?(&.whitespace?)
    end

    def self.without_times(s : String) : String
      s.gsub(TIME, "<time>")
    end

    # Cut back to the start of a word, so `ord-81` and `ord-82` share `ord-` and not `ord-8`.
    protected def self.common_prefix(a : String, b : String) : Int32
      limit = {a.size, b.size}.min
      n = 0
      ca, cb = Char::Reader.new(a), Char::Reader.new(b)
      while n < limit && ca.current_char == cb.current_char
        n += 1
        ca.next_char
        cb.next_char
      end
      return n if n == a.size && n == b.size
      while n > 0 && a[n - 1].alphanumeric?
        n -= 1
      end
      n
    end

    protected def self.common_suffix(a : String, b : String, prefix : Int32) : Int32
      limit = {a.size, b.size}.min - prefix
      ra, rb = a.reverse, b.reverse
      n = 0
      ca, cb = Char::Reader.new(ra), Char::Reader.new(rb)
      while n < limit && ca.current_char == cb.current_char
        n += 1
        ca.next_char
        cb.next_char
      end
      while n > 0 && ra[n - 1].alphanumeric?
        n -= 1
      end
      # Padding alone (`==`) is part of the filler: a third token may be padded differently.
      ra[0, n].each_char.any?(&.alphanumeric?) || ra[0, n].each_char.any? { |c| c == '"' || c == '>' } ? n : 0
    end
  end

  # The normal run's answer to one step, and what a second normal run changed about it. A value
  # the two disagree on (an order id, a CSRF token) moves by itself, so a variant is not
  # reported for moving it again.
  class Reference
    # Past this a body is compared by size and digest: a line diff over megabytes would hold the
    # fiber the TUI paints on.
    MAX_TEXT = 512 * 1024
    # Leaves read out of one JSON body.
    MAX_LEAVES = 5_000
    # The longest value or line a change carries.
    MAX_VALUE = 400
    # The key of the response code. A code is one of the two the normal run gave, or a change.
    STATUS = "HTTP status"

    getter unsteady : Array(String)
    @facts : Hash(String, String)
    @again : Hash(String, String)?
    @json : Hash(String, String)?
    @json_again : Hash(String, String)?
    @moving : Array(Shape)
    @optional : Set(String)
    # Lists the two normal runs returned with different lengths, as `path[`.
    @lists : Set(String)

    def initialize(@reply : Reply, @second : Reply? = nil)
      @facts = Reference.head_facts(@reply)
      @again = @second.try { |r| Reference.head_facts(r) }
      @json = Reference.json_facts(@reply.body)
      @json_again = @second.try { |r| Reference.json_facts(r.body) }
      @moving = [] of Shape
      @optional = Set(String).new
      @lists = Set(String).new
      @unsteady = [] of String
      learn
    end

    def compare(other : Reply) : Comparison
      changes = [] of Change
      note = nil
      compare_facts(@facts, @again, Reference.head_facts(other), changes)
      theirs = Reference.json_facts(other.body)
      if (mine = @json) && theirs
        compare_facts(mine, @json_again, theirs, changes)
      else
        note = compare_text(other, changes)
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
        when "location"     then facts["Location"] = clip(value)
        when "content-type" then facts["Content-Type"] = value.split(';').first.strip.downcase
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

    # A JSON body as `path => value`, or nil when it is not one JSON document.
    def self.json_facts(body : Bytes?) : Hash(String, String)?
      return nil if body.nil? || body.empty? || body.size > MAX_TEXT
      first = body.find { |b| b != 0x20 && b != 0x09 && b != 0x0a && b != 0x0d }
      return nil unless first == '{'.ord || first == '['.ord
      facts = {} of String => String
      leaves(RawJson.parse(String.new(body)), "", facts)
      facts
    rescue JSON::ParseException
      nil
    end

    private def self.leaves(node : JSON::Any, path : String, into : Hash(String, String)) : Nil
      return if into.size >= MAX_LEAVES
      if (hash = node.as_h?) && !hash.empty?
        hash.each { |key, value| leaves(value, member(path, key), into) }
      elsif (list = node.as_a?) && !list.empty?
        list.each_with_index { |value, i| leaves(value, "#{path.presence || "$"}[#{i}]", into) }
      else
        into[path.presence || "$"] = clip(node.to_json)
      end
    end

    # `path` in the grammar `JsonPath` reads, so a change can become a Retest assertion.
    private def self.member(path : String, key : String) : String
      if !key.empty? && key.each_char.all? { |c| c.ascii_alphanumeric? || c == '_' || c == '-' }
        return path.empty? ? key : "#{path}.#{key}"
      end
      quote = key.includes?('"') ? '\'' : '"'
      "#{path.presence || "$"}[#{quote}#{key}#{quote}]"
    end

    # The body as units a line diff can compare. Minified HTML is one line, so a page with a long
    # one is split at its tags too. nil when it is not text, or too large to compare as text.
    def self.units(body : Bytes?) : Array(String)?
      return [] of String if body.nil? || body.empty?
      return nil if body.size > MAX_TEXT || body.includes?(0_u8)
      units = [] of String
      String.new(body).scrub.each_line do |line|
        if line.size > 300 && line.includes?('<')
          line.split(/(?=<)/) { |part| units << part.strip unless part.blank? }
        else
          units << line.rstrip
        end
      end
      units
    end

    def self.clip(s : String) : String
      s.size > MAX_VALUE ? "#{s[0, MAX_VALUE - 1]}…" : s
    end

    # ── the comparison ────────────────────────────────────────────────────────

    private def compare_facts(mine : Hash(String, String), again : Hash(String, String)?,
                              theirs : Hash(String, String), changes : Array(Change)) : Nil
      mine.each do |key, was|
        now = theirs[key]?
        next if now == was || unsteady?(key, was, again, now)
        changes << Change.new(key, was, now)
      end
      theirs.each do |key, now|
        next if mine.has_key?(key) || again.try(&.has_key?(key)) || in_unsteady_list?(key)
        changes << Change.new(key, nil, now)
      end
    end

    # Did the second normal run move `key` by itself, and is `now` another value of that kind?
    private def unsteady?(key : String, was : String, again : Hash(String, String)?, now : String?) : Bool
      return false unless again
      return true if in_unsteady_list?(key)
      second = again[key]?
      return true if second == now || second.nil?
      return false if second == was || now.nil? || key == STATUS
      return Shape.new(was, second).fits?(now) if key == "Location"
      return false unless Reference.kind(now).in?(Reference.kind(was), Reference.kind(second))
      # A number or a boolean has no shape to keep.
      return true unless was.starts_with?('"')
      Shape.new(was, second).fits?(now)
    end

    # A list the two normal runs returned with different lengths: its rows cannot be paired.
    private def in_unsteady_list?(key : String) : Bool
      @lists.any? { |list| key.starts_with?(list) }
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

    private def compare_text(other : Reply, changes : Array(Change)) : String?
      mine = Reference.units(@reply.body)
      theirs = Reference.units(other.body)
      unless mine && theirs
        return if @reply.body == other.body || opaque_unsteady?
        changes << Change.new("body", Reference.digest(@reply.body), Reference.digest(other.body))
        return "the body is binary or over #{MAX_TEXT // 1024} KB, so it was compared as a whole"
      end
      a = mine.reject { |unit| @optional.includes?(unit) }
      b = theirs.reject { |unit| @optional.includes?(unit) }
      rows, cut = Repeater::Diff.lines_past_cap(a.map { |u| canonical(u) }, b.map { |u| canonical(u) })
      Reference.hunks(rows, a, b) do |gone, came|
        paired = {gone.size, came.size}.min
        paired.times { |i| changes << Change.new("", Reference.clip(gone[i].strip), Reference.clip(came[i].strip)) }
        gone.skip(paired).each { |line| changes << Change.new("", Reference.clip(line.strip), nil) }
        came.skip(paired).each { |line| changes << Change.new("", nil, Reference.clip(line.strip)) }
      end
      cut ? "the bodies are long; only their first #{Repeater::Diff::MAX_LINES} changed lines were compared" : nil
    end

    # Every run of changed lines, as the ORIGINAL lines of each side.
    protected def self.hunks(rows : Array(Repeater::DiffLine), a : Array(String), b : Array(String),
                             & : Array(String), Array(String) ->) : Nil
      ia = ib = 0
      gone = [] of String
      came = [] of String
      rows.each do |row|
        case row.kind
        in .same?
          yield gone, came unless gone.empty? && came.empty?
          gone = [] of String
          came = [] of String
          ia += 1
          ib += 1
        in .del?
          a[ia]?.try { |line| gone << line }
          ia += 1
        in .add?
          b[ib]?.try { |line| came << line }
          ib += 1
        end
      end
      yield gone, came unless gone.empty? && came.empty?
    end

    # A line that is one of the moving ones, as a name for which: two of them compare equal.
    private def canonical(unit : String) : String
      @moving.each_with_index { |shape, i| return "\0#{i}" if shape.fits?(unit) }
      unit
    end

    protected def self.digest(body : Bytes?) : String
      return "empty" if body.nil? || body.empty?
      "#{body.size} bytes, sha256 #{Digest::SHA256.hexdigest(body)[0, 12]}"
    end

    # ── what moves by itself ──────────────────────────────────────────────────

    # Lines a body may have that a shape is learnt for. Each is tried against every line.
    MAX_SHAPES = 200

    private def learn : Nil
      return unless second = @second
      learn_facts(@facts, @again)
      if (mine = @json) && (again = @json_again)
        learn_facts(mine, again)
      else
        learn_text(second)
      end
      @unsteady.uniq!
    end

    private def learn_facts(mine : Hash(String, String), again : Hash(String, String)?) : Nil
      return unless again
      (mine.keys | again.keys).each do |key|
        next if mine[key]? == again[key]?
        if (list = key.rindex('[')) && key[list + 1]?.try(&.ascii_number?) && !(mine.has_key?(key) && again.has_key?(key))
          @lists << key[0..list]
          key = key[0, list]
        end
        @unsteady << key
      end
    end

    private def learn_text(second : Reply) : Nil
      a = Reference.units(@reply.body)
      b = Reference.units(second.body)
      unless a && b
        @unsteady << "body" if opaque_unsteady?
        return
      end
      rows, _ = Repeater::Diff.lines_past_cap(a, b)
      lines = 0
      Reference.hunks(rows, a, b) do |gone, came|
        paired = {gone.size, came.size}.min
        lines += {gone.size, came.size}.max
        paired.times { |i| @moving << Shape.new(gone[i], came[i]) if @moving.size < MAX_SHAPES }
        gone.skip(paired).each { |line| @optional << line }
        came.skip(paired).each { |line| @optional << line }
      end
      @unsteady << Gori.plural(lines, "body line") if lines > 0
    end

    private def opaque_unsteady? : Bool
      second = @second
      !second.nil? && second.body != @reply.body
    end
  end
end
