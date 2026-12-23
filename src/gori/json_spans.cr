require "json"
require "./json_path"

module Gori
  # WHERE things are in a JSON document, as byte offsets into the bytes it arrived as — so a
  # caller can splice into those bytes instead of re-serializing them.
  #
  # `JSON.parse(..).to_json` is not a no-op on a captured body, and for an injector that has to
  # keep "everything else byte-exact" every difference is a different request (#1183):
  #
  #   - a duplicated member (`{"dup":"first","dup":"second"}`, the parser-differential probe) is
  #     folded to its last value, so a first-wins target stops seeing the value it was sent;
  #   - numbers are converted (`1.0e2` → `100.0`), and one past Int64/Float64 raises outright;
  #   - string escapes (`\u00e9`, `\/`) and all whitespace are re-spelled.
  #
  # `RawJson` keeps members and numbers too, but through the pull parser, which reports
  # values and not their offsets — so it can re-emit a document, not edit one in place.
  #
  # Validity is decided by `RawJson.valid?` (a byte lexer that checks syntax without converting
  # numbers), so this accepts what `JSON.parse` does minus the number-range failures and plus an
  # unpaired surrogate escape (`decode_string`); the walk after it only has to find structure in bytes already known
  # to be one JSON value. Byte-wise throughout: a string value may carry bytes that are not
  # valid UTF-8, and they are never touched.
  module JsonSpans
    extend self

    # One member of an object: its decoded key, where the key's opening quote sits, and the
    # byte span of its value (a string's span includes its quotes).
    record Member, key : String, value_start : Int32, value_end : Int32, key_start : Int32 do
      def string?(bytes : Bytes) : Bool
        bytes[value_start] == '"'.ord
      end
    end

    # One object or array. `tail` is where a new member/element appends: just past the last
    # one's value, or just past the opening bracket when the container is empty — so an insert
    # there leaves the document's own whitespace where it was.
    class Container
      getter open : Int32
      getter children = [] of Container
      getter members = [] of Member
      # An array's element value spans, in order (an object keeps `members` instead).
      getter elements = [] of {Int32, Int32}
      property tail : Int32
      property close : Int32 = -1
      # The key a member is still waiting for its value under, and where that value started.
      property pending_key : String? = nil
      property pending_key_start : Int32 = -1
      property pending_start : Int32 = -1

      def initialize(@open : Int32, @object : Bool)
        @tail = @open + 1
      end

      def object? : Bool
        @object
      end

      def empty? : Bool
        @tail == @open + 1
      end

      # A nested container opens as this one's next value.
      def adopt(child : Container) : Nil
        @children << child
        @pending_start = child.open
      end
    end

    # The root OBJECT (its own members only), or nil when `bytes` is not exactly one JSON value
    # or its root is not an object.
    def root_object(bytes : Bytes) : Container?
      return nil unless valid?(bytes)
      container(bytes, root_start(bytes)).try { |r| r if r.object? }
    end

    # One scalar anywhere in the document. `pointer` is its RFC 6901 address (`/filter/ids/0`),
    # `label` how a person reads it (`filter.ids[0]`), `key` the nearest member name above it.
    record Leaf, pointer : String, label : String, key : String, depth : Int32,
      value_start : Int32, value_end : Int32

    # The scalars of `bytes`, the root's own first, then level by level in document order. Of an
    # array only the first element is entered: its siblings are the same field again. nil when
    # `bytes` is not one JSON value holding members or elements.
    def leaves(bytes : Bytes, cap : Int32) : Array(Leaf)?
      return nil unless valid?(bytes) && (root = walk(bytes))
      acc = [] of Leaf
      queue = Deque({Container, Leaf}){ {root, Leaf.new("", "", "", 0, 0, 0)} }
      while acc.size < cap && (entry = queue.shift?)
        node, at = entry
        child = 0
        each_leaf_slot(node, at) do |leaf|
          # Containers are listed in the order their values appear, so one cursor pairs them.
          while (c = node.children[child]?) && c.open < leaf.value_start
            child += 1
          end
          if c && c.open == leaf.value_start
            queue << {c, leaf}
          elsif acc.size < cap
            acc << leaf
          end
        end
      end
      acc
    end

    private def each_leaf_slot(node : Container, at : Leaf, & : Leaf ->) : Nil
      unless node.object?
        if first = node.elements.first?
          yield Leaf.new("#{at.pointer}/0", "#{at.label}[0]", at.key, at.depth + 1, first[0], first[1])
        end
        return
      end
      node.members.each do |m|
        step = m.key.includes?('~') || m.key.includes?('/') ? m.key.gsub('~', "~0").gsub('/', "~1") : m.key
        label = at.label.empty? ? m.key : "#{at.label}.#{m.key}"
        yield Leaf.new("#{at.pointer}/#{step}", label, m.key, at.depth + 1, m.value_start, m.value_end)
      end
    end

    # The root object's members as {raw key bytes, value start, value end}, read at the top
    # level only: nil when the root is not an object, the top level is malformed or cut short, or
    # it holds more than `max` members. Bounded work for a remote-chosen body: nested values are
    # stepped over byte by byte (strings whole), nothing below the root is validated or
    # materialised, and keys are not decoded.
    def shallow_members(bytes : Bytes, max : Int32) : Array({Bytes, Int32, Int32})?
      i = skip_ws(bytes, 0)
      return nil unless at?(bytes, i, '{')
      out = [] of {Bytes, Int32, Int32}
      i = skip_ws(bytes, i + 1)
      return closed_at?(bytes, i) ? out : nil if at?(bytes, i, '}')
      loop do
        return nil unless out.size < max && at?(bytes, i, '"')
        member = shallow_member(bytes, i) || return nil
        out << member
        i = skip_ws(bytes, member[2])
        return closed_at?(bytes, i) ? out : nil if at?(bytes, i, '}')
        return nil unless at?(bytes, i, ',')
        i = skip_ws(bytes, i + 1)
      end
    end

    # {raw key, value start, value end} for the member whose key opens at `i`, or nil.
    private def shallow_member(bytes : Bytes, i : Int32) : {Bytes, Int32, Int32}?
      key_end = string_end(bytes, i)
      colon = skip_ws(bytes, key_end)
      return nil unless at?(bytes, colon, ':')
      v = skip_ws(bytes, colon + 1)
      return nil unless v < bytes.size
      e = case bytes[v]
          when '{'.ord, '['.ord then skip_container(bytes, v)
          when '"'.ord          then string_end(bytes, v)
          else                       scalar_end(bytes, v)
          end
      e == v ? nil : {bytes[i + 1, {key_end - i - 2, 0}.max], v, e}
    end

    private def at?(bytes : Bytes, i : Int32, c : Char) : Bool
      i < bytes.size && bytes[i] == c.ord
    end

    # The root's closing brace sits at `i` and nothing but whitespace follows it.
    private def closed_at?(bytes : Bytes, i : Int32) : Bool
      skip_ws(bytes, i + 1) == bytes.size
    end

    private def skip_ws(bytes : Bytes, i : Int32) : Int32
      while i < bytes.size && whitespace?(bytes[i])
        i += 1
      end
      i
    end

    # Object nodes reachable from the root, breadth-first (shallow-first) in document order,
    # capped at `cap` — the order `JSON::Any` hashes would be walked in, duplicates included.
    # nil when `bytes` is not exactly one JSON value; empty when it is one that holds no object.
    def objects(bytes : Bytes, cap : Int32) : Array(Container)?
      return nil unless valid?(bytes)
      acc = [] of Container
      return acc unless r = walk(bytes)
      queue = Deque(Container){r}
      until queue.empty? || acc.size >= cap
        node = queue.shift
        acc << node if node.object?
        node.children.each { |c| queue << c }
      end
      acc
    end

    # `bytes` with `fragment` (member text, e.g. `"k":"v"`) appended to each of `nodes`, every
    # other byte copied through. Comma-joined onto a non-empty object; bare into an empty one.
    def append_members(bytes : Bytes, nodes : Array(Container), fragment : String) : Bytes
      io = IO::Memory.new(bytes.size + nodes.size * (fragment.bytesize + 1))
      pos = 0
      nodes.sort_by(&.tail).each do |n|
        io.write(bytes[pos, n.tail - pos])
        io << ',' unless n.empty?
        io << fragment
        pos = n.tail
      end
      io.write(bytes[pos, bytes.size - pos])
      io.to_slice
    end

    # `bytes` with the value at `steps` replaced by `value` (JSON text) or, when `value` is nil,
    # that member/element removed with exactly one adjoining comma; setting a missing LAST key
    # appends it to its object. Every other byte is copied through. nil when nothing changes:
    # not one JSON value, an empty path, a missing intermediate, a type mismatch or an index
    # out of range. A duplicated key is set last-wins, as `JsonPath.resolve` reads it, and
    # removed in every copy.
    def edit(bytes : Bytes, steps : Array(JsonPath::Step), value : String?) : Bytes?
      return nil if steps.empty? || !valid?(bytes)
      node = parent(bytes, steps) || return nil
      ents = entries(node)
      unless i = locate(node, ents, steps.last)
        key = steps.last.key
        return value && key && node.object? ? append_members(bytes, [node], "#{key.to_json}:#{value}") : nil
      end
      return splice(bytes, ents[i][1], ents[i][2], value) if value
      # A duplicated key goes entirely: removing the last copy alone would let the earlier one
      # become the value every last-wins reader sees. All copies in one pass: the body is
      # remote-chosen, and a walk per copy was quadratic (and recursed) on `{"a":1,"a":1,…}`.
      return remove(bytes, ents, [i]) unless node.object?
      key = node.members[i].key
      remove(bytes, ents, (0...ents.size).select { |j| node.members[j].key == key })
    end

    # The container the last of `steps` is looked up in, or nil when the path breaks before it.
    private def parent(bytes : Bytes, steps : Array(JsonPath::Step)) : Container?
      node = container(bytes, root_start(bytes)) || return nil
      steps[...-1].each do |st|
        ents = entries(node)
        i = locate(node, ents, st) || return nil
        node = container(bytes, ents[i][1]) || return nil
      end
      node
    end

    # Where the root value of bytes `valid?` accepted begins.
    private def root_start(bytes : Bytes) : Int32
      bytes.index { |b| !whitespace?(b) } || 0
    end

    # The object or array opening at `open` with only ITS members/elements (no `children`), or
    # nil when a scalar sits there. A nested value is skipped to its close without being
    # materialised, so an edit costs the containers on its path rather than the whole body: a
    # wide `{"x":[{},{},…]}` once allocated over a GiB to edit its first key.
    private def container(bytes : Bytes, open : Int32) : Container?
      b = bytes[open]
      return nil unless b == '{'.ord || b == '['.ord
      c = Container.new(open, b == '{'.ord)
      i = open + 1
      loop do
        b = bytes[i]
        if b == '}'.ord || b == ']'.ord
          c.close = i
          return c
        elsif b == '{'.ord || b == '['.ord
          j = skip_container(bytes, i)
          value_at(c, i, j)
          i = j
        elsif b == '"'.ord
          i = read_string(bytes, i, c)
        elsif b == ','.ord || b == ':'.ord || whitespace?(b)
          i += 1
        else
          j = scalar_end(bytes, i)
          value_at(c, i, j)
          i = j
        end
      end
    end

    # Index just past the container opening at `from`, strings stepped over whole.
    private def skip_container(bytes : Bytes, from : Int32) : Int32
      depth = 0
      i = from
      while i < bytes.size
        case bytes[i]
        when '"'.ord
          i = string_end(bytes, i)
          next
        when '{'.ord, '['.ord
          depth += 1
        when '}'.ord, ']'.ord
          return i + 1 if (depth -= 1) == 0
        end
        i += 1
      end
      bytes.size
    end

    # The entries at `drop` (ascending) out of `ents`, each run of adjacent ones with exactly one
    # adjoining comma.
    private def remove(bytes : Bytes, ents : Array({Int32, Int32, Int32}), drop : Array(Int32)) : Bytes
      io = IO::Memory.new(bytes.size)
      pos = k = 0
      while k < drop.size
        a = b = drop[k]
        while (k += 1) < drop.size && drop[k] == b + 1
          b = drop[k]
        end
        from, to = if nxt = ents[b + 1]?
                     {ents[a][0], nxt[0]} # the run, its comma and the spacing up to the next
                   elsif a > 0
                     {ents[a - 1][2], ents[b][2]} # the comma before a trailing run, and it
                   else
                     {ents[a][0], ents[b][2]}
                   end
        io.write(bytes[pos, from - pos])
        pos = to
      end
      io.write(bytes[pos, bytes.size - pos])
      io.to_slice
    end

    # {entry start, value start, value end} per member (the entry starts at its key) or element.
    private def entries(node : Container) : Array({Int32, Int32, Int32})
      return node.elements.map { |(s, e)| {s, s, e} } unless node.object?
      node.members.map { |m| {m.key_start, m.value_start, m.value_end} }
    end

    private def locate(node : Container, ents : Array({Int32, Int32, Int32}), st : JsonPath::Step) : Int32?
      if node.object?
        key = st.key || return nil
        node.members.rindex { |m| m.key == key }
      else
        idx = st.index || return nil
        idx += ents.size if idx < 0
        idx if 0 <= idx < ents.size
      end
    end

    private def splice(bytes : Bytes, from : Int32, to : Int32, text : String) : Bytes
      io = IO::Memory.new(bytes.size - (to - from) + text.bytesize)
      io.write(bytes[0, from])
      io << text
      io.write(bytes[to, bytes.size - to])
      io.to_slice
    end

    # Is `bytes` exactly one JSON value? `RawJson.valid?`: the stdlib lexer without its number
    # conversion, plus the trailing-data check it skips after a root scalar.
    def valid?(bytes : Bytes) : Bool
      return false if bytes.empty?
      RawJson.valid?(String.new(bytes))
    end

    # The structural walk over bytes `valid?` accepted. Iterative, so nesting depth costs heap
    # rather than stack (the lexer above already caps it).
    private def walk(bytes : Bytes) : Container?
      stack = [] of Container
      root = nil.as(Container?)
      i = 0
      while i < bytes.size
        b = bytes[i]
        if b == '{'.ord || b == '['.ord
          c = Container.new(i, b == '{'.ord)
          stack.last?.try(&.adopt(c))
          root ||= c
          stack << c
          i += 1
        elsif b == '}'.ord || b == ']'.ord
          stack.pop.close = i
          i += 1
          stack.last?.try { |top| value_done(top, i) }
        elsif b == '"'.ord
          i = read_string(bytes, i, stack.last?)
        elsif b == ','.ord || b == ':'.ord || whitespace?(b)
          i += 1
        else # a number, true, false or null
          j = scalar_end(bytes, i)
          stack.last?.try { |top| value_at(top, i, j) }
          i = j
        end
      end
      root
    end

    # A string at `from`: the key a member opens with when `top` is an object waiting for one,
    # otherwise a value. Returns the index just past it.
    private def read_string(bytes : Bytes, from : Int32, top : Container?) : Int32
      j = string_end(bytes, from)
      return j unless top
      if top.object? && top.pending_key.nil?
        top.pending_key = decode_key(bytes, from, j)
        top.pending_key_start = from
      else
        value_at(top, from, j)
      end
      j
    end

    # A string token (quotes included) of a document `valid?` accepted, decoded. The one valid
    # token the stdlib decoder raises on is an unpaired surrogate escape (`"\ud83d"`); that one
    # comes back as its source spelling between the quotes — deterministic, so a key read here
    # still names the same member at every call.
    def decode_string(token : String) : String
      String.from_json(token)
    rescue JSON::ParseException
      token.byte_slice(1, token.bytesize - 2)
    end

    # A key token at `from...stop`. One with no escape is its own bytes: the common case, and the
    # one that keeps a walk over a large body from running the pull parser once per key.
    private def decode_key(bytes : Bytes, from : Int32, stop : Int32) : String
      inner = bytes[from + 1, stop - from - 2]
      inner.includes?('\\'.ord.to_u8) ? decode_string(String.new(bytes[from, stop - from])) : String.new(inner)
    end

    # A scalar value occupies `start...stop` inside `c`.
    private def value_at(c : Container, start : Int32, stop : Int32) : Nil
      c.pending_start = start
      value_done(c, stop)
    end

    # A member's (or element's) value ended at `stop`.
    private def value_done(c : Container, stop : Int32) : Nil
      c.tail = stop
      unless c.object?
        c.elements << {c.pending_start, stop}
        return
      end
      if key = c.pending_key
        c.members << Member.new(key, c.pending_start, stop, c.pending_key_start)
      end
      c.pending_key = nil
    end

    # Index just past the closing quote of the string opening at `from`.
    private def string_end(bytes : Bytes, from : Int32) : Int32
      i = from + 1
      while i < bytes.size
        case bytes[i]
        when '\\'.ord then i += 2
        when '"'.ord  then return i + 1
        else               i += 1
        end
      end
      bytes.size
    end

    # Index just past the number/literal starting at `from`.
    private def scalar_end(bytes : Bytes, from : Int32) : Int32
      j = from
      while j < bytes.size
        b = bytes[j]
        break if b == ','.ord || b == '}'.ord || b == ']'.ord || whitespace?(b)
        j += 1
      end
      j
    end

    private def whitespace?(b : UInt8) : Bool
      b == ' '.ord || b == '\t'.ord || b == '\n'.ord || b == '\r'.ord
    end
  end
end
