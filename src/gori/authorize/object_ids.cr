require "uri"
require "../cache_deception"
require "../outbound"
require "../proxy/codec/content_decode"
require "../proxy/codec/http1"
require "../repeater/flow_request"
require "../store/models"
require "./engine"
require "./identity"
require "./passive"

module Gori::Authorize
  # The OBJECT ID test (#2308): does one identity get another identity's object by asking for its
  # id? An ordinary run swaps the headers under one captured URL; this one also swaps one path
  # segment or query value, so each identity's own id is asked for by everybody.
  #
  # For every id, its owner's answer is the baseline, each other identity asks for the same id,
  # and a last request goes out with no credentials. Every send goes through `Engine#run`, so
  # the connection, slot, refresh and `Outbound` rules are the ordinary run's.
  #
  # `Judge` alone cannot decide this one: its fingerprint skips numbers, so two users' records
  # of one shape read `same`, and a server that ignores the id and returns the caller's own
  # record would be reported. `refine` therefore keeps `same` only when the answer holds what
  # only the owner's answer holds. It never strengthens a verdict.
  module ObjectIds
    # The one method tested: a HEAD has no body to say whose object came back, and any other
    # method would act on the other user's object.
    METHOD = "GET"

    # Why the request or the values cannot make a test, in a sentence a surface can print.
    class Invalid < Gori::Error
    end

    # One place in the request-target that can hold an id.
    struct Position
      enum Kind
        Path
        Query
      end

      getter kind : Kind
      # Path: the 1-based segment, empty ones not counted. Query: the parameter's name.
      getter name : String
      # The raw value there, as captured.
      getter value : String
      # The value's byte span in the request-target.
      getter at : Int32

      def initialize(@kind : Kind, @name : String, @value : String, @at : Int32)
      end

      # How a CLI or MCP caller names it.
      def spec : String
        @kind.path? ? "path:#{@name}" : (@name.starts_with?("path:") ? "query:#{@name}" : @name)
      end

      def label : String
        @kind.path? ? "path #{@name}" : "?#{@name}"
      end

      # `target` with this value replaced, every other byte kept.
      def replace(target : String, value : String) : String
        tail = @at + @value.bytesize
        "#{target.byte_slice(0, @at)}#{value}#{target.byte_slice(tail, target.bytesize - tail)}"
      end
    end

    # The request-target the replay sends, before any id is swapped in.
    def self.request_target(detail : Store::FlowDetail) : String
      Proxy::Codec::Http1.request_target_line(Repeater::FlowRequest.build(detail).bytes)
    end

    # Every place in `target` that can hold an id, path first, in the order written.
    def self.positions(target : String) : Array(Position)
      found = [] of Position
      fragment = target.byte_index('#'.ord) || target.bytesize
      mark = target.byte_index('?'.ord).try { |i| i < fragment ? i : nil }
      n = 0
      each_piece(target, 0, mark || fragment, '/') do |at, piece|
        next if piece.empty?
        n += 1
        found << Position.new(Position::Kind::Path, n.to_s, piece, at)
      end
      if mark
        each_piece(target, mark + 1, fragment, '&') do |at, piece|
          name, sep, value = piece.partition('=')
          next if name.empty? || sep.empty?
          found << Position.new(Position::Kind::Query, name, value, at + name.bytesize + 1)
        end
      end
      found
    end

    private def self.each_piece(text : String, from : Int32, to : Int32, sep : Char, & : Int32, String ->) : Nil
      at = from
      while at <= to
        stop = text.byte_index(sep.ord, at)
        stop = to if stop.nil? || stop > to
        yield at, text.byte_slice(at, stop - at)
        at = stop + 1
      end
    end

    # The position a form starts on: an id-looking query value under an id-looking name, else the
    # last id-looking path segment, else any id-looking value, else the last path segment.
    def self.likely(positions : Array(Position)) : Position?
      positions.find { |p| p.kind.query? && p.name =~ /(id|uuid|guid)\z/i && id_like?(p.value) } ||
        positions.reverse_each.find { |p| p.kind.path? && id_like?(p.value) } ||
        positions.find { |p| id_like?(p.value) } ||
        positions.reverse_each.find(&.kind.path?) || positions.first?
    end

    # A number, a UUID, a long hex or an opaque token with a digit in it; not `v1`.
    private def self.id_like?(value : String) : Bool
      v = value.scrub
      return true if v.matches?(/\A\d+\z/)
      v.size >= 5 && v.matches?(/\d/) && v.matches?(/\A[A-Za-z0-9_.~%=-]+\z/)
    end

    # The one position `spec` names (`path:2`, `user_id`, `query:user_id`), or raises `Invalid`.
    def self.find(positions : Array(Position), spec : String) : Position
      hits = if m = spec.match(/\Apath:(\d+)\z/)
               positions.select { |p| p.kind.path? && p.name == m[1] }
             else
               name = spec.lchop("query:")
               positions.select { |p| p.kind.query? && p.name == name }
             end
      return hits.first if hits.size == 1
      if hits.empty?
        have = positions.map { |p| "#{p.spec} (#{p.value})" }.join(", ")
        raise Invalid.new("the request has no #{spec.inspect}" +
                          (have.empty? ? "; its URL holds no path segment or query value" : "; it has #{have}"))
      end
      raise Invalid.new("#{spec.inspect} appears #{hits.size} times in the query, so which one holds the id is unclear")
    end

    # Which identity owns which id. Identities are kept by NAME: the values are the operator's,
    # and the headers behind a name are read when the run starts.
    struct Test
      getter position : Position
      getter owners : Array({String, String})

      def initialize(@position : Position, @owners : Array({String, String}))
      end

      # From what a surface was given: `values` by identity name, a blank one leaving that
      # identity out. The baseline identity owns the captured value unless told otherwise.
      def self.build(position : Position, values : Array({String, String}),
                     identities : Array(Identity)) : Test
        given = {} of String => String
        values.each do |(name, value)|
          id = identities.find { |i| i.name.compare(name, case_insensitive: true) == 0 } ||
               raise Invalid.new("no identity is called #{name.inspect} (there are #{identities.map(&.name).join(", ")})")
          raise Invalid.new("#{id.name} is given two ids; one identity owns one") if given.has_key?(id.name)
          given[id.name] = value
        end
        if base = identities.find(&.baseline?)
          given[base.name] = position.value unless given.has_key?(base.name)
        end
        owners = identities.compact_map do |i|
          given[i.name]?.try { |v| v.empty? ? nil : {i.name, v} }
        end
        new(position, owners).tap(&.check)
      end

      # Raises `Invalid` when these ids cannot be compared.
      def check : Nil
        if @owners.size < 2
          raise Invalid.new("two identities need an id of their own, and only #{@owners.size} " \
                            "#{@owners.size == 1 ? "has" : "have"} one")
        end
        seen = {} of String => String
        @owners.each do |(name, value)|
          unless Proxy::Codec::Http1.request_token_safe?(value)
            raise Invalid.new("#{name}'s id holds whitespace or a control byte, which would break the request line; percent-encode it")
          end
          if other = seen[value]?
            raise Invalid.new("#{other} and #{name} have the same id, so there is no other user's object to ask for")
          end
          seen[value] = name
        end
      end

      # The participants among `identities`, in the order the ids were given.
      private def participants(identities : Array(Identity)) : Array({Identity, String})
        @owners.map do |(name, value)|
          id = identities.find { |i| i.name == name } ||
               raise Invalid.new("the identity #{name.inspect} no longer exists")
          {id, value}
        end
      end

      # One engine run per id: the id, and the identities that ask for it. The owner is the
      # baseline and the credential-less control is LAST.
      def runs(identities : Array(Identity)) : Array({String, Array(Identity)})
        parts = participants(identities)
        control = ObjectIds.control(parts.map(&.[0]), identities)
        parts.map do |(owner, value)|
          others = parts.map(&.[0]).reject(&.same?(owner)).map(&.with_baseline(false))
          {value, [owner.with_baseline(true)] + others + [control]}
        end
      end

      # How many requests `run` sends if nothing stops it.
      def send_count(detail : Store::FlowDetail, identities : Array(Identity)) : Int32
        runs(identities).sum { |(_, ids)| 1 + Passive.changing_identity_count(detail, ids) }
      end

      # The target each run sends, for a scope check before any of them goes out.
      def targets(detail : Store::FlowDetail) : Array(String)
        captured = ObjectIds.request_target(detail)
        @owners.map { |(_, value)| @position.replace(captured, value) }
      end

      # The captured target with the id's place marked, for a list row: `/orders/{2 ids}`.
      def template(captured : String) : String
        @position.replace(captured, "{#{@owners.size} ids}")
      end
    end

    # The request with no credentials: what everybody can read is nobody's private object. Every
    # header a participant sets or drops goes too, since that is where the session was said to
    # be (`X-Api-Key` as much as `Cookie`).
    def self.control(participants : Array(Identity), identities : Array(Identity)) : Identity
      strip = CacheDeception::ANONYMOUS_STRIP.dup
      participants.each { |i| strip.concat(i.set_headers.map(&.[0])).concat(i.remove_headers) }
      strip.uniq!(&.downcase)
      strip.reject! { |name| name.compare("host", case_insensitive: true) == 0 }
      taken = participants.map(&.name.downcase)
      name = {"anonymous", "no-credentials", "no-credentials (control)"}.find { |n| !taken.includes?(n) } || "control"
      Identity.new(name, remove_headers: strip)
    end

    # Why this flow cannot be tested, or nil. `Passive.manual_skip_reason` over the
    # identities that take part, after the method rule.
    def self.skip_reason(detail : Store::FlowDetail, test : Test, identities : Array(Identity)) : Symbol?
      return :not_get unless detail.row.method.upcase == METHOD
      return :pseudo_header_head if Repeater::FlowRequest.pseudo_header_head?(detail.request_head)
      return :identity_gone unless test.owners.all? { |(name, _)| identities.any?(&.name.==(name)) }
      Passive.manual_skip_reason(detail, test.runs(identities).first[1][..-2])
    end

    # Send the whole test. nil when `stop` ended it early: a test missing one identity's own
    # answer has nothing to judge the others by.
    def self.run(engine : Engine, detail : Store::FlowDetail, test : Test,
                 identities : Array(Identity), stop : Proc(Bool)? = nil) : Target?
      targets = test.targets(detail)
      groups = [] of Array(Trial)
      blocked = 0_i64
      reason = nil.as(String?)
      test.runs(identities).each_with_index do |(value, ids), i|
        part = engine.run(detail, ids, stop, request_target: targets[i]) || return nil
        last = part.trials.size - 1
        groups << part.trials.map_with_index { |t, n| t.copy_with(object: value, control: n == last) }
        blocked += part.blocked
        reason ||= part.blocked_reason
      end
      row = detail.row
      Target.new(row.id > 0 ? row.id : nil, row.method, row.url,
        refine(groups, test.owners.map(&.[1])), blocked, reason, test.position.label)
    end

    # Weaken every `same` the answers do not support, one group per id. Pure, so it is spec'd
    # without a socket.
    def self.refine(groups : Array(Array(Trial)), ids : Array(String)) : Array(Trial)
      ignore = Set(Bytes).new
      ids.each do |id|
        tokens(id.to_slice, ignore)
        tokens(URI.decode(id).to_slice, ignore)
      end
      groups.flat_map do |group|
        owner = group.find!(&.baseline?)
        control = group.find(&.control?)
        group.map do |t|
          next t unless t.verdict.same?
          next t.copy_with(verdict: Verdict::Review, note: "the object looks public") if t.control?
          own = groups.each.compact_map(&.find { |o| o.baseline? && o.identity == t.identity }).first?
          why = weakness(owner, t, own, control, ignore)
          why ? t.copy_with(verdict: Verdict::Review, note: why) : t
        end
      end
    end

    # Why `t`, which `Judge` called the same as `owner`'s answer, is not evidence that `t`'s
    # identity got `owner`'s object; nil when it is. `own` is what `t`'s identity gets for its
    # own id. What only the owner's answer holds is the evidence, and it has to outweigh what
    # only `own` holds: a page may still greet the caller by name, and two answers fetched in
    # the same second share a timestamp.
    private def self.weakness(owner : Trial, t : Trial, own : Trial?, control : Trial?,
                              ignore : Set(Bytes)) : String?
      return "#{t.identity}'s own request failed, so there is nothing to compare this with" if own.nil? || own.summary.error
      theirs = answer_tokens(owner, ignore)
      mine = answer_tokens(own, ignore)
      only_theirs = theirs - mine
      return "the two objects' answers look alike, so whose this is can't be told" if only_theirs.empty?
      got = answer_tokens(t, ignore)
      evidence = only_theirs & got
      only_mine = mine - theirs
      if evidence.size <= (only_mine & got).size
        return "this looks like #{t.identity}'s own object, not #{owner.identity}'s"
      end
      return "the request without credentials failed, so this could be public" if control.nil? || control.summary.error
      # Never sent: it would have been the owner's request byte for byte.
      return "#{owner.identity}'s own request carries no credentials, so the object is public" if control.verdict.no_effect?
      public_too = (evidence & answer_tokens(control, ignore)).size
      return "it answers the same without credentials, so it looks public" if public_too * 2 >= evidence.size
      nil
    end

    private def self.answer_tokens(t : Trial, ignore : Set(Bytes)) : Set(Bytes)
      found = Set(Bytes).new
      t.summary.location.try { |l| tokens(l.to_slice, found) }
      decoded, _ = Proxy::Codec::ContentDecode.decode(t.response_head, t.response_body)
      (decoded || t.response_body).try { |body| tokens(body, found) }
      found - ignore
    end

    # The runs of letters, digits, `_` and non-ASCII bytes in `text`, as slices of it.
    private def self.tokens(text : Bytes, into : Set(Bytes)) : Nil
      start = nil.as(Int32?)
      text.each_with_index do |b, i|
        if b >= 0x80_u8 || b == 0x5f_u8 || b.unsafe_chr.ascii_alphanumeric?
          start ||= i
        elsif s = start
          into << text[s, i - s]
          start = nil
        end
      end
      start.try { |s| into << text[s, text.size - s] }
    end
  end
end
