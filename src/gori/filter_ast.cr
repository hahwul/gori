require "levenshtein"
require "./scope_url"

module Gori
  # The boolean grammar shared by every filter surface — History QL, Intercept catch
  # rules, Repeater sub-tabs, Issues and Probe. It owns ONLY the shape of a query
  # (how tokens are cut, grouped and combined); what a single token MEANS stays with
  # each backend, because they legitimately differ (QL compiles to SQL and drops a bad
  # numeric term, Probe keeps a half-typed `-host:` matching everything so the list
  # doesn't blank out mid-keystroke). Backends fold a parsed tree into their own
  # representation with `build`.
  #
  #   host:acme status:>=500          AND is implicit (whitespace)
  #   host:a AND host:b               ...and also spellable, since typing AND and
  #                                   having it silently free-text was a trap
  #   host:a OR host:b                OR
  #   (host:a OR host:b) -method:GET  parentheses group; `-` negates one term
  #   NOT (host:cdn OR host:static)   NOT negates a term OR a whole group
  #   -(host:cdn OR host:static)      ...and so do `-(` and `NOT(` fused to the paren
  #   host:"my host"  "two words"     quotes keep spaces inside one token
  #
  # `AND`/`OR`/`NOT` are recognised UPPERCASE-only and unquoted, so the far more
  # common case of searching for the words "and"/"or"/"not" still works; quote them
  # ("AND") to force a literal even in caps. Precedence is NOT > AND > OR.
  module FilterAst
    # One `field:value` / `field~value` / bare-word predicate — the leaf every backend
    # parses for itself. `text` is normalised for matching (quotes and the leading `-`
    # removed); `source` is the chunk exactly as typed, which diagnostics echo back
    # (QL's `analyze`) and Tab-completion splices over.
    #
    # `negate` rides on the LEAF rather than becoming a NotNode because the backends
    # disagree about negating an EMPTY value — `-host:` filters nothing in Probe but
    # matches nothing in Issues — and that difference is deliberate and spec-pinned in
    # both. A NotNode wrapper would silently unify them. `NOT term` desugars onto this
    # same flag, so the keyword and the `-` prefix stay exactly equivalent.
    struct Term
      getter text : String
      getter source : String
      getter? negate : Bool
      getter source_start : Int32

      def initialize(@text : String, @source : String, @negate : Bool = false, @source_start : Int32 = -1)
      end

      # `NOT` applied to a single term: flip the flag rather than nest, so
      # `NOT host:a` and `-host:a` compile to the identical leaf.
      def negated : Term
        Term.new(@text, @source, !@negate, @source_start)
      end
    end

    abstract class Node
    end

    class TermNode < Node
      getter term : Term

      def initialize(@term : Term)
      end
    end

    # AND / OR over two or more children (the parser never builds a 1-child group).
    class AndNode < Node
      getter children : Array(Node)

      def initialize(@children : Array(Node))
      end
    end

    class OrNode < Node
      getter children : Array(Node)

      def initialize(@children : Array(Node))
      end
    end

    # `NOT (group)` only — `NOT term` desugars onto Term#negate above.
    class NotNode < Node
      getter child : Node

      def initialize(@child : Node)
      end
    end

    # --- lexing --------------------------------------------------------------

    private enum Tok
      Word
      And
      Or
      Not
      LParen
      RParen
    end

    # `start`/`size` are the lexeme's character span in the ORIGINAL query (quotes
    # included), which is what syntax highlighting paints over.
    private record Lexeme, tok : Tok, term : Term?, start : Int32, size : Int32

    # Cut the query into lexemes. Whitespace separates chunks unless it sits inside
    # double quotes; a quote is a grouping device only (it never survives into `text`).
    #
    # PARENTHESES are position-sensitive on purpose. A URL path is full of them
    # (`path:/a(b)`), and treating every paren as syntax would break queries that work
    # today. So `(` opens a group only at the START of a chunk, and `)` closes one only
    # at the END of a chunk AND only while a group is actually open. `path:/a(b)` is
    # therefore one literal word, while `(host:a OR host:b)` groups as written. Quote
    # the value (`path:"/a(b)"`) to force a literal in any position.
    private def self.lex(query : String) : Array(Lexeme)
      acc = [] of Lexeme
      depth = 0
      each_chunk(query) do |raw, chars, quoted_any, at|
        # `-(` and `NOT(` — a negation marker FUSED to the paren that opens a group — read as
        # `NOT (`. Without this the `(` was not at the start of its chunk, so it stayed a literal
        # character: `-(host:a OR host:b)` lexed as the negated free-text word `(host:a` OR'd
        # with `host:b)` — an answer that looks plausible on the list and is the opposite of
        # what was typed. Both spellings are the natural ones for anyone who has written a
        # boolean expression before, and `-term`/`NOT term` being equivalent everywhere else made
        # `-(` in particular look supported. The marker must itself be unquoted, like every other
        # operator, so `"-(a"` still searches for that literal text. Looped, and behind any
        # parens already open in this chunk, so `(NOT(a))` and `-(-(a))` read the way they nest.
        chars, raw, at, opened = lex_fused_negations(chars, raw, at, acc)
        depth += opened
        lead = 0
        while lead < chars.size && chars[lead][0] == '(' && !chars[lead][1]
          lead += 1
        end
        trail = 0
        # `depth + lead` — a chunk may open and close its own group (`(a)`).
        while trail < chars.size - lead &&
              chars[chars.size - 1 - trail][0] == ')' && !chars[chars.size - 1 - trail][1] &&
              depth + lead - trail > 0
          trail += 1
        end

        # `raw` is contiguous in the source (quoted whitespace is kept, unquoted
        # whitespace ended the chunk), so a source position is just `at + index`.
        lead.times { |k| acc << Lexeme.new(Tok::LParen, nil, at + k, 1) }
        depth += lead

        word_len = raw.size - lead - trail
        text = String.build { |io| chars[lead, chars.size - lead - trail].each { |c| io << c[0] } }
        unless text.empty?
          acc << Lexeme.new(word_tok(text, quoted_any),
            word_term(text, raw[lead, word_len], chars[lead][1], at + lead),
            at + lead, word_len)
        end

        trail.times { |k| acc << Lexeme.new(Tok::RParen, nil, at + lead + word_len + k, 1) }
        depth -= trail
      end
      acc
    end

    # Emit every `(`-run + fused negation marker at the head of a chunk, in order, and hand back
    # the chunk with them cut off: `((-(NOT(a` yields `( ( - ( NOT` and leaves `(a` for the
    # ordinary paren/word cut. The parens emitted here are counted in the returned `opened` so
    # `lex` can keep its `depth` right. Only parens that precede a marker are consumed — a run
    # with no marker after it is left for `lex`'s own lead-paren pass.
    private def self.lex_fused_negations(chars : Array({Char, Bool}), raw : String, at : Int32,
                                         acc : Array(Lexeme)) : {Array({Char, Bool}), String, Int32, Int32}
      opened = 0
      loop do
        parens = 0
        while parens < chars.size && chars[parens][0] == '(' && !chars[parens][1]
          parens += 1
        end
        skip = fused_negation(chars[parens..])
        break if skip == 0
        parens.times { |k| acc << Lexeme.new(Tok::LParen, nil, at + k, 1) }
        acc << Lexeme.new(Tok::Not, nil, at + parens, skip)
        opened += parens
        chars = chars[(parens + skip)..]
        raw = raw[(parens + skip)..]
        at += parens + skip
      end
      {chars, raw, at, opened}
    end

    # How many leading characters of a chunk are a negation marker fused to a group-opening
    # `(` — 1 for `-(`, 3 for `NOT(`, 0 when the chunk starts any other way. Every character
    # involved must be unquoted: a quoted `-` or `(` is literal text (see `word_term`, and the
    # paren rule in `lex`).
    private def self.fused_negation(chars : Array({Char, Bool})) : Int32
      return 0 if chars.size < 2
      return 1 if chars[0] == {'-', false} && chars[1] == {'(', false}
      return 0 if chars.size < 4
      return 3 if chars[0] == {'N', false} && chars[1] == {'O', false} && chars[2] == {'T', false} && chars[3] == {'(', false}
      0
    end

    # Keywords are UPPERCASE and unquoted; anything else is a searchable word.
    private def self.word_tok(text : String, quoted_any : Bool) : Tok
      return Tok::Word if quoted_any
      case text
      when "AND" then Tok::And
      when "OR"  then Tok::Or
      when "NOT" then Tok::Not
      else            Tok::Word
      end
    end

    # A leading `-` negates, but only with something after it — a lone `-` is a word
    # (the backends that free-text it have always done so) — and only when the `-`
    # itself was typed OUTSIDE quotes, so `"-a"` searches for the literal text `-a`
    # exactly as `"AND"` searches for the literal word. The test is the QUOTED FLAG OF
    # THAT ONE CHARACTER, not `quoted_any`: `-host:"my host"` quotes only the value and
    # must still negate. This is the single place negation is decided — `word_spans`
    # paints from the Term it produces rather than re-deriving the rule, so the colour
    # cannot drift from the parse.
    private def self.word_term(text : String, source : String, lead_quoted : Bool, start : Int32) : Term
      if !lead_quoted && text.starts_with?('-') && text.size > 1
        Term.new(text[1..], source, true, start)
      else
        Term.new(text, source, false, start)
      end
    end

    # Split on unquoted whitespace, yielding the chunk as typed (`raw`), its chars with
    # the quote marks removed and each flagged as quoted-or-not, whether the chunk
    # carried any quoting at all (which suppresses keyword recognition), and the chunk's
    # starting character offset in `query`.
    #
    # Inside quotes, `\"` is a literal `"` (there was no other way to put one in a needle, so
    # `body:"\"role\":\"admin\""` searches the JSON). `\\` stays both characters, so a regex's
    # escaped backslash keeps its meaning and `"a\\"` still closes; any other `\` is literal.
    private def self.each_chunk(query : String, & : String, Array({Char, Bool}), Bool, Int32 ->) : Nil
      raw = String::Builder.new
      chars = [] of {Char, Bool}
      quoted_any = false
      in_quote = false
      escape = false
      start = 0
      pending = false

      query.each_char_with_index do |ch, i|
        if ch == '"' && !escape
          start = i unless pending
          in_quote = !in_quote
          quoted_any = true
          raw << ch
          pending = true
        elsif ch.whitespace? && !in_quote
          if pending
            yield raw.to_s, chars, quoted_any, start
            raw = String::Builder.new
            chars = [] of {Char, Bool}
            quoted_any = false
            pending = false
          end
        else
          start = i unless pending
          raw << ch
          escape = push_char(chars, ch, in_quote, escape)
          pending = true
        end
      end
      chars << {'\\', true} if escape
      yield raw.to_s, chars, quoted_any, start if pending
    end

    # Append `ch` to a chunk's chars, resolving the `\` escape `each_chunk` describes. Returns
    # whether a quoted `\` is now held back waiting for the char after it.
    private def self.push_char(chars : Array({Char, Bool}), ch : Char, in_quote : Bool, escape : Bool) : Bool
      if escape
        chars << {'\\', true} unless ch == '"'
        if ch == '"' || ch == '\\'
          chars << {ch, true}
          return false
        end
      end
      return true if in_quote && ch == '\\'
      chars << {ch, in_quote}
      false
    end

    # --- parsing -------------------------------------------------------------

    # Parse a query into a tree, or nil when it holds nothing to match on. Deliberately
    # FORGIVING about structure: these queries are re-parsed on every keystroke, so an
    # unclosed `(` simply closes at end-of-input and a dangling operator is ignored,
    # rather than blanking the list while the user is still typing.
    def self.parse(query : String) : Node?
      lexemes = lex(query)
      return nil if lexemes.empty?
      node, pos = parse_or(lexemes, 0, 0)
      # The lexer never emits an unmatched `)`, so a leftover one is the depth cap's: an
      # over-deep `(` is consumed but its `)` is not. Stopping there silently dropped every
      # term after the deep group (a filter that BROADENS), so skip it and AND the rest in.
      parts = node ? [node] : [] of Node
      while pos < lexemes.size
        pos += 1 if lexemes[pos].tok.r_paren?
        more, pos = parse_or(lexemes, pos, 0)
        parts << more if more
      end
      parts.size > 1 ? AndNode.new(parts) : parts.first?
    end

    # Deepest paren/NOT nesting the recursive descent will follow before it stops
    # recursing. No real query nests more than a handful of levels; a fuzzed or hostile one
    # (`((((…))))` / `NOT NOT NOT …` thousands deep) used to recurse one native stack frame
    # per level and SIGSEGV the process — and every filter surface (History QL, Probe,
    # Sitemap, Issues, the TUI filter bar, MCP) parses through here, so it was the widest
    # crash. Past the cap the descent degrades FORGIVINGLY: an over-deep group parses as if
    # empty, exactly like the existing `()` handling, so `parse_and` flattens the excess
    # parens and still picks up any real term underneath rather than crashing or blanking.
    MAX_PARSE_DEPTH = 256

    # `depth` counts only the recursion that actually deepens the tree — a `(` group or a
    # `NOT` — since the parse_or→parse_and→parse_unary→parse_primary cycle stays at one
    # level. Bounding it bounds the native stack.
    private def self.parse_or(lx : Array(Lexeme), pos : Int32, depth : Int32) : {Node?, Int32}
      return {nil, pos} if depth > MAX_PARSE_DEPTH
      node, pos = parse_and(lx, pos, depth)
      children = node ? [node] : [] of Node
      while pos < lx.size && lx[pos].tok.or?
        pos += 1
        rhs, pos = parse_and(lx, pos, depth)
        children << rhs if rhs
      end
      return {nil, pos} if children.empty?
      {children.size == 1 ? children.first : OrNode.new(children), pos}
    end

    # AND binds tighter than OR. The operator is optional: adjacent terms combine with
    # AND, which is what whitespace has always meant here.
    private def self.parse_and(lx : Array(Lexeme), pos : Int32, depth : Int32) : {Node?, Int32}
      children = [] of Node
      loop do
        while pos < lx.size && lx[pos].tok.and? # explicit AND, or a stray one
          pos += 1
        end
        break if pos >= lx.size || lx[pos].tok.or? || lx[pos].tok.r_paren?
        before = pos
        node, pos = parse_unary(lx, pos, depth)
        if node
          children << node
        elsif pos == before
          # No node AND no progress: the dangling-`)` case parse_primary leaves for the
          # enclosing group. Anything else would spin here.
          break
        end
        # A nil node that DID consume input is an empty group (`()`, `("")`, `(AND)`) or
        # a `NOT` over one. Skip just that group and keep going — breaking here would
        # silently discard every remaining term in the chain, turning `host:a () x:1`
        # into a bare `host:a` that no diagnostic could see (the dropped lexemes never
        # reach `analyze`, so it still reported `clean?`). On a security proxy a filter
        # that quietly BROADENS is the dangerous direction.
      end
      return {nil, pos} if children.empty?
      {children.size == 1 ? children.first : AndNode.new(children), pos}
    end

    private def self.parse_unary(lx : Array(Lexeme), pos : Int32, depth : Int32) : {Node?, Int32}
      return {nil, pos} if depth > MAX_PARSE_DEPTH
      # Consume the whole `NOT` run in a LOOP rather than one recursion per keyword. Recursing
      # meant the depth cap cut the run in its MIDDLE: the innermost call returned nil having
      # consumed one `NOT` per level, `parse_and` re-descended on what was left, and the count
      # that happened to SURVIVE decided polarity. So a 257-deep run matched exactly what a
      # 256-deep run excluded — the complement of the query, silently, with exit 0 and no
      # warning. The cap's contract is that an over-deep parse degrades FORGIVINGLY (an
      # over-deep group parses as if empty); returning the complement is the opposite of that,
      # and on a security tool a filter that quietly inverts is worse than one that errors —
      # it hides the rows the operator was looking for. A run is one frame and one tree level
      # now, so the paren cap alone bounds the native stack.
      negations = 0
      while pos < lx.size && lx[pos].tok.not?
        negations += 1
        pos += 1
      end
      if negations > 0
        node, pos = parse_primary(lx, pos, depth + 1)
        return {nil, pos} unless node
        return {node, pos} if negations.even? # NOT NOT x == x, at any depth
        # A lone term flips its own flag; only a group needs a wrapper.
        return {node.is_a?(TermNode) ? TermNode.new(node.term.negated) : NotNode.new(node), pos}
      end
      parse_primary(lx, pos, depth)
    end

    private def self.parse_primary(lx : Array(Lexeme), pos : Int32, depth : Int32) : {Node?, Int32}
      return {nil, pos} if pos >= lx.size
      lexeme = lx[pos]
      if lexeme.tok.l_paren?
        node, pos = parse_or(lx, pos + 1, depth + 1)
        pos += 1 if pos < lx.size && lx[pos].tok.r_paren? # tolerate the unclosed group
        return {node, pos}
      end
      if term = lexeme.term
        return {TermNode.new(term), pos + 1}
      end
      # A `)` reached here only via a dangling `NOT )` — leave it for the enclosing
      # group to consume, so the paren depth stays balanced.
      {nil, pos}
    end

    # Every leaf, left to right, for callers that report on terms rather than match
    # with them (QL's `analyze` / `invalid_regex_terms`).
    def self.terms(node : Node?) : Array(Term)
      acc = [] of Term
      collect(node, acc)
      acc
    end

    # The terms in the runs the operator typed back to back: a run is a stretch of words with only
    # whitespace between them, so an operator (`OR`, `AND`, `NOT`) or a paren ends it, and a quoted
    # chunk is one word however much whitespace it holds. For the hints that read several words as
    # ONE thing typed apart (`status >= 400`, `path~` then `^/login`): `terms` flattens the tree, so
    # it cannot say which words were adjacent, and a substring test against the query text paired
    # words that only sat together inside a quote.
    #
    # The lexer says which words are adjacent; the PARSER says what each one is. A lexed word does
    # not know about a `NOT` in front of it (`NOT NOT x` is plain, `NOT (a b)` negates the group and
    # leaves its leaves alone, `NOT (a)` flips the leaf), so each word is replaced by the parse
    # tree's term at the same position, which is how `terms` reports it. The two line up one for
    # one, since the parser keeps every word in order; if a depth-capped parse ever dropped one,
    # the lexed terms are used as they are rather than misaligned.
    def self.adjacent_runs(query : String) : Array(Array(Term))
      lexemes = lex(query)
      parsed = terms(parse(query))
      words = lexemes.count { |lx| lx.tok.word? && lx.term }
      runs = [] of Array(Term)
      run = [] of Term
      i = 0
      lexemes.each do |lx|
        if lx.tok.word? && (t = lx.term)
          run << (parsed.size == words ? parsed[i] : t)
          i += 1
        else
          runs << run unless run.empty?
          run = [] of Term
        end
      end
      runs << run unless run.empty?
      runs
    end

    # NOTE: `out` is a Crystal keyword and cannot be passed as an argument — hence `acc`.
    private def self.collect(node : Node?, acc : Array(Term)) : Nil
      case node
      when TermNode then acc << node.term
      when NotNode  then collect(node.child, acc)
      when AndNode  then node.children.each { |c| collect(c, acc) }
      when OrNode   then node.children.each { |c| collect(c, acc) }
      end
    end

    # Pull the terms a backend handles ITSELF out of a query, returning them plus the
    # residual for the normal parser. For a surface that owns a field the shared backend
    # knows nothing about — Sitemap's `tag:`, which has no SQL column and filters the
    # built TREE rather than the rows — the alternative is re-tokenising with
    # `String#split`, which sees no quotes, no parens and no `-`/`NOT`, so `tag:"my tag"`
    # tore in half and `NOT tag:done` INCLUDED what it was asked to exclude.
    #
    # Cutting from the same lexer means a hand-rolled field gets the grammar's quoting
    # and negation for free. It does NOT get the boolean structure: the residual is
    # rejoined with spaces, so extracted terms end up ANDed with whatever is left.
    # Callers that care must say so (see SitemapView's tag note).
    #
    # NOTE: iterated by index rather than `each` — `yield` inside a block is what the
    # Crystal compiler refuses here.
    def self.partition(query : String, & : Term -> Bool) : {Array(Term), String}
      taken = [] of Term
      kept = [] of String
      lexemes = lex(query)
      i = 0
      while i < lexemes.size
        # A run of NOT keywords sitting directly before a term desugars ONTO that term —
        # `parse_unary` does exactly this — and the desugaring happens at parse time, not
        # in the lexer, so a lexeme-level scan would hand back `tag:done` unnegated and
        # leave a bare `NOT` dangling in the residual. Take the run with the term.
        run = 0
        while i + run < lexemes.size && lexemes[i + run].tok.not?
          run += 1
        end
        nxt = lexemes[i + run]?
        if run > 0 && nxt && (nt = nxt.term) && yield nt
          taken << (run.odd? ? nt.negated : nt)
          i += run + 1
          next
        end
        # `NOT (tag:x)` — same desugar, but the NOT sits before a GROUP. An LParen lexeme
        # has `term == nil`, so the run-before-term branch never fires for it.
        if run > 0 && nxt && nxt.tok.l_paren?
          # First locate the matching `)` and learn whether the group holds ANY owned term.
          scan = i + run
          depth = 0
          has_taken = false
          close = scan # last lexeme index that belongs to this group (unclosed ⇒ to EOF)
          while scan < lexemes.size
            lx = lexemes[scan]
            if lx.tok.l_paren?
              depth += 1
            elsif lx.tok.r_paren?
              depth -= 1
              if depth == 0
                close = scan
                break
              end
            elsif (t = lx.term) && yield t
              has_taken = true
            end
            close = scan
            scan += 1
          end

          unless has_taken
            # No owned term in the group → keep the WHOLE `NOT ( … )` verbatim in the residual
            # (source spans, so the parens and NOTs survive) rather than decomposing it. The old
            # walk emitted only the inner terms + parens and DROPPED the leading NOT, so a group
            # made entirely of the OTHER backend's terms lost its negation: Sitemap's residual for
            # `NOT (host:cdn OR host:static)` — the module's own example — came back as
            # `( host:cdn OR host:static )` and `QL.parse` then SHOWED only cdn/static, the exact
            # inversion the surrounding fixes exist to prevent. A term-less group can't feed
            # `taken` anyway, so verbatim is both correct and lossless here.
            first = lexemes[i]
            last = lexemes[close]
            kept << query[first.start, (last.start + last.size) - first.start]
            i = close + 1
            next
          end

          # The group DOES own terms: decompose it, pushing the run's polarity down to each
          # taken term (De Morgan holds because `taken` is ANDed). `NOT (tag:done)` used to
          # take `tag:done` UNNEGATED; now the run negates it. XOR with a `-` already on the
          # leaf. Non-owned structure stays in the residual (a MIXED group can't round-trip
          # through a flat AND — documented — but a homogeneous all-owned group is exact).
          # The run negates the residual half too: dropping it ANDed every non-owned term
          # in POSITIVE, so `NOT (tag:wip OR host:cdn)` showed only cdn. An even run cancels.
          kept << "NOT" if run.odd?
          j = i + run
          depth = 0
          while j < lexemes.size
            lx = lexemes[j]
            if lx.tok.l_paren?
              depth += 1
              kept << query[lx.start, lx.size]
              j += 1
            elsif lx.tok.r_paren?
              depth -= 1
              kept << query[lx.start, lx.size]
              j += 1
              break if depth == 0
            else
              # Consume a run of INNER `NOT` keywords the same way the top-level loop does, so
              # the grammar's `-x == NOT x` equivalence holds inside the group too: an inner
              # `NOT` lexeme (term "NOT", rejected by the field predicate) used to fall into the
              # residual and the term took ONLY the outer run's polarity — so `NOT (NOT tag:a)`
              # EXCLUDED what `NOT (-tag:a)` included. Combine the inner run with `run`, negate once.
              inner = 0
              while j + inner < lexemes.size && lexemes[j + inner].tok.not?
                inner += 1
              end
              nx = lexemes[j + inner]?
              if inner > 0 && nx && (t = nx.term) && yield t
                taken << ((run + inner).odd? ? t.negated : t)
                j += inner + 1
              elsif inner == 0 && (t = lx.term) && yield t
                taken << (run.odd? ? t.negated : t)
                j += 1
              else
                kept << query[lx.start, lx.size]
                j += 1
              end
            end
          end
          i = j
          next
        end
        lx = lexemes[i]
        t = lx.term
        if t && yield t
          taken << t
        else
          kept << query[lx.start, lx.size]
        end
        i += 1
      end
      {taken, kept.join(' ')}
    end

    # --- is this token a field use at all? -----------------------------------

    # A backend with no dotted field at all — the Issues and Probe bars.
    EMPTY_NAMESPACES = [] of String

    # Is a `name<sep>value` token even SHAPED like a field query — i.e. is reading `name` as a
    # field name a reading of what the operator wrote at all?
    #
    # Every backend cuts at the first separator unconditionally, which is right for MATCHING:
    # an unknown name free-texts the whole token, so the predicate is the same either way. It
    # is not right for DIAGNOSIS, which is the half that says "you spelled a field wrong" — and
    # said about `http://acme.test/x`, the commonest paste a proxy's filter bar ever takes, it
    # is a lie. So the three shapes below say the token was never meant as a field:
    #
    #   * a value starting `//`: the token is `scheme://…`, a URL;
    #   * a name that is not an identifier: it must begin with an ASCII letter (so `12:34` — a
    #     timestamp, a port, an IPv6 run — is free text) and hold only letters, digits and `_`,
    #     plus `.` ONLY behind one of the `namespaces` this backend advertises, since a dotted
    #     name is otherwise an authority (`acme.test:8443`) and not a namespace guess;
    #   * an UNDOTTED name nothing in the vocabulary is close to, over a value that is nothing
    #     but a PORT: the token is `host:port` for a host with no dot in it — `localhost:8080`,
    #     `api:3000`, the address of every dev server a proxy ever fronts — which the dot rule
    #     cannot see. "Close to" is the backend's own suggester, so a typo with a numeric value
    #     (`stauts:500`) stays field-shaped with its suggestion attached.
    #
    # `known` is passed already answered and the suggester as a BLOCK, because the block runs
    # only on the port branch: this is called per token on a path that also paints every frame.
    #
    # Lives here rather than beside one backend for the reason the rest of this module does:
    # it was written once for QL's refusals, and the highlighter — a second surface asking the
    # identical question — re-derived it from the separator alone and painted every pasted URL
    # as a typo. One home, five bars.
    #
    # `namespaces` is an ARRAY and not an Enumerable on purpose: `Hash#each_key` hands back a
    # single-use Iterator, and one passed down a loop over several terms answers the first and
    # is exhausted for the rest — a dotted name in the second term would read as an authority.
    # Pseudo-field names operators reach for to pin a flow by id: `id:1`, `flow:1`, `flow_id:1`.
    # They have numeric values that `port_like?` would otherwise read as `host:port` authorities
    # (like `localhost:8080`, `api:3000`), hiding the fact that QL has no id: field.
    ID_FIELDS = %w[id flow flow_id]

    def self.field_shaped?(name : String, value : String, known : Bool,
                           namespaces : Array(String) = EMPTY_NAMESPACES, &) : Bool
      return true if known
      return false if value.starts_with?("//")
      return false unless name[0]?.try(&.ascii_letter?)
      return false unless name.each_char.all? { |c| c.ascii_alphanumeric? || c == '_' || c == '.' }
      if name.includes?('.')
        return false if dotted_authority?(name, value)
        return namespaces.any? { |prefix| name.starts_with?(prefix) }
      end
      return true if ID_FIELDS.includes?(name.downcase)
      !(port_like?(value.partition(AFTER_AUTHORITY).first) && yield.nil?)
    end

    # `request.acme.test:8443`: a host that happens to start like a namespace. No field has two dots.
    def self.dotted_authority?(name : String, value : String) : Bool
      name.count('.') > 1 && port_like?(value.partition(AFTER_AUTHORITY).first)
    end

    # One to five ASCII digits — the shape of a TCP port, and of nothing a field value has to
    # be that a known field would not already have claimed.
    def self.port_like?(value : String) : Bool
      value.size.in?(1..5) && value.each_char.all?(&.ascii_number?)
    end

    # What a backend looks for in the whole URL too, when free text could name more than one part
    # of an address (`https://acme.test/login`, `acme.test/login`, `localhost:3000`), which no
    # single column holds. nil for a path alone (`/login`), which is in the target, and for a
    # scheme with nothing after it (`https://`), which is in every URL.
    def self.address(text : String) : String?
      slash = text.index('/')
      if slash && (text.starts_with?("//") || (slash > 0 && text[slash - 1] == ':'))
        return nil if text[slash..].lstrip('/').empty?
      elsif slash.nil? || slash == 0
        return nil unless text.each_char.cons_pair.any? { |(a, b)| a == ':' && b.ascii_number? }
      end
      as_url(text)
    end

    # The name in punycode and no default port, as the URL column spells them.
    private def self.as_url(text : String) : String
      scheme, sep, rest = text.partition("://")
      scheme, rest = "", text if sep.empty?
      stop = rest.index(AFTER_AUTHORITY) || rest.size
      host = rest[0...stop]
      host = ScopeUrl.ascii(host.downcase) unless host.ascii_only?
      case scheme.downcase
      when "https" then host = host.rchop(":443")
      when "http"  then host = host.rchop(":80")
      end
      "#{scheme}#{sep}#{host}#{rest[stop..]}"
    end

    AFTER_AUTHORITY = /[\/?#]/

    # The name and port a `host:` value spells when it is an address and not a bare name, or nil.
    # A name outside ASCII comes back as the punycode a request carries it in.
    def self.host_address(value : String) : {String, Int32?}?
      rest = value.partition("://").last.presence || value
      rest = rest.partition(AFTER_AUTHORITY).first
      port = nil
      if rest.starts_with?('[')
        name, _, tail = rest.lchop.partition(']')
        port = tail.lchop(':').to_i? if tail.starts_with?(':')
      else
        name = rest
        head, _, tail = rest.rpartition(':')
        # More than one colon is an IPv6 address, which has no brackets to end at.
        name, port = head, tail.to_i? if !head.empty? && !head.includes?(':') && port_like?(tail)
      end
      name = ScopeUrl.ascii(name.downcase) unless name.ascii_only?
      {name, port} unless name.empty? || name == value
    end

    # The spelling a name a backend does NOT implement most likely meant, or nil when nothing
    # is close enough that printing it would be help rather than a guess.
    #
    # An UNAMBIGUOUS prefix before edit distance, because the two disagree about the commonest
    # typo there is — a field name typed short. `meth` is two edits from `method` and two from
    # `path`, so distance alone answers `path`; `method` is the only candidate `meth` prefixes.
    #
    # Tolerance 2 (1 under four characters, where two edits is most of the word) is what makes
    # `hsot` → `host` work at all: a transposition costs two edits and Levenshtein's own default
    # tolerance refuses it. Wider than that stops being a suggestion — and a ONE-letter name gets
    # no distance pass at all: one edit from `s` is every one- and two-letter name in the pool
    # (`ws`, Probe's `st`), so only an unambiguous prefix can say what it meant.
    #
    # `candidates` is the backend's pool, passed rather than looked up: QL's is `FIELDS` plus
    # its aliases, the Issues bar's is five names, and a shared list would suggest a field the
    # bar in front of the operator does not have.
    # Reached from the span highlighter, which repaints the bar EVERY FRAME — so its cost was
    # measured rather than assumed (`bench/filter_shape_bench.cr`): 8.6 µs and 1.15 kB on the
    # one road that gets here, and the allocation is `Levenshtein.find`'s, not this `select`'s.
    # Rewriting the prefix pass as a loop moved neither number, so it stayed a `select`.
    #
    # A field with a unit or a kind spelled after it (`status_code`, `duration_ms`, `host_name`)
    # is that field: the names other tools and HAR use, too long for the distance pass.
    NAME_SUFFIXES = %w[_code _name _ms _bytes _text]

    def self.suggest(name : String, candidates : Array(String)) : String?
      return nil if name.empty?
      prefixed = candidates.select(&.starts_with?(name))
      near = if prefixed.size == 1
               prefixed.first
             elsif (tail = NAME_SUFFIXES.find { |t| name.ends_with?(t) }) && candidates.includes?(name.rchop(tail))
               name.rchop(tail)
             elsif name.size > 1
               Levenshtein.find(name, candidates, name.size < 4 ? 1 : 2)
             end
      # Never the name itself. A caller may hold a name the pool contains — the gate's own
      # `status` under `~`, say — and "did you mean `status~`?" about `status~` is noise that
      # reads like a bug, because it is one.
      near == name ? nil : near
    end

    # The first token in `query` that is SHAPED like a field but names one this backend does
    # not implement, with the separator it was written with and the spelling it most likely
    # meant. nil when every field-shaped token is known.
    #
    # This is the answer an empty list owes its operator. Every backend here free-texts an
    # unknown field, so `hostt:api` runs a literal substring search, matches nothing, and reads
    # exactly like "this project has no such traffic" — the two answers a filter bar must never
    # give in the same words. `gori run` has refused it since #884 and MCP errors on it; the
    # TUI is interactive and must NOT refuse (an operator types `meth` on the way to `method:`),
    # so it says so once the list it produced is empty.
    #
    # Driven by the same lexer the backends compile through, so what is reported as a field is
    # exactly what would ACT as one — a quoted `"hsot:a"` included, since the grammar strips
    # quotes before any backend splits a token.
    record UnknownField, name : String, sep : Char, suggestion : String?

    def self.unknown_field(query : String, seps : String,
                           known : Proc(String, Char, Bool),
                           namespaces : Array(String),
                           candidates : Array(String)) : UnknownField?
      terms(parse(query)).each do |term|
        text = term.text
        sep = nil.as(Int32?)
        text.each_char_with_index do |ch, i|
          next if i == 0 # a leading separator is free text, not an empty field name
          if seps.includes?(ch)
            sep = i
            break
          end
        end
        next unless si = sep
        name = text[0...si].downcase
        op = text[si]
        value = text[(si + 1)..]
        # Unknown under EVERY separator this bar accepts, not merely under the one typed. A
        # name the backend HAS but not under `~` (QL's `status~`) is a wrong-operator term that
        # the backend DROPS rather than free-texts, so it is a different diagnosis with a
        # different fix — and reported here it came out as "did you mean `status~`?".
        next if seps.each_char.any? { |c| known.call(name, c) }
        # Computed once and handed to both: the shape rule consults it (an undotted name no
        # field is close to, over a port, is an authority) and the note prints it.
        near = suggest(name, candidates)
        next unless field_shaped?(name, value, false, namespaces) { near }
        return UnknownField.new(name, op, near)
      end
      nil
    end

    # The one sentence every surface says about it. ONE wording, here rather than at each bar,
    # for the reason `InterceptFilter.unsupported_reason` gives: an operator who reads it on one
    # surface must recognise it on the next.
    #
    # `refused`: a headless surface that turned the query down before running it, so "matched
    # nothing" would be a claim about a search that never happened (`Issues::Filter.refusal`).
    #
    # `id_note`: what a bar that is not over flows says about `id:` instead of QL's line.
    def self.unknown_field_note(u : UnknownField, *, refused : Bool = false, id_note : String? = nil) : String
      bad = "#{u.name}#{u.sep}"
      if near = u.suggestion
        "unknown field `#{bad}` — did you mean `#{near}#{u.sep}`?"
      elsif ID_FIELDS.includes?(u.name.downcase)
        "unknown field `#{bad}` — #{id_note || "QL has no `#{u.name}:` field; select flows by row or id"}"
      elsif refused
        "unknown field `#{bad}` — not searched; set lenient to search it as text"
      else
        "unknown field `#{bad}` — it is searched as text, and matched nothing"
      end
    end

    # --- syntax highlighting -------------------------------------------------

    enum SpanKind
      Operator     # AND / OR / NOT, and the `-` prefix (which means the same thing)
      Paren        # a `(`/`)` that actually groups
      Field        # the `host:` / `body~` prefix, separator included
      UnknownField # ...spelled like a field, but one the BACKEND does not implement
      Value        # what follows a field separator
      Quote        # the `"` marks themselves
      Plain        # a bare free-text word
    end

    record Span, start : Int32, size : Int32, kind : SpanKind

    # Classify a query for highlighting, driven by the SAME lexer the parser runs. That
    # equivalence is the point: whatever is painted as an operator is exactly what ACTS
    # as one, so a lowercase `or`, a quoted "AND", and a `(` inside a value all stay
    # plain — the colour tells you how the query will really be read.
    #
    # Spans are ordered and non-overlapping, but need not cover every character
    # (whitespace between terms is skipped); callers fill gaps with their base colour.
    #
    # `seps` is which characters this BACKEND accepts as a field separator, and it is
    # not decoration: only QL implements the `~` regex operator, so painting `title~x`
    # as a field in the Issues bar would advertise a match that backend will never
    # perform (it free-texts the whole token instead). Structure is shared; the operator
    # set is not, so the caller states it. See `SEPS_FIELD` / `SEPS_FIELD_REGEX`.
    SEPS_FIELD       = ":"
    SEPS_FIELD_REGEX = ":~"

    # `known`, when given, is the backend's "do I implement this field name, WITH this separator?"
    # and it exists for exactly the reason `seps` does, one level down. `seps` already stops a
    # bar painting an operator it does not run; this stops one painting a FIELD it does not have.
    # `hsot:acme` is a typo whose whole token gets free-texted — it matches nothing real — and
    # every bar rendered it in the same confident blue as `host:acme`, so the one visible signal
    # said the query was fine. Naming a namespace made it worse: `resp.status:200` is a reasonable
    # guess at a real prefix, and QL now DROPS it, while the bar still called it a field.
    #
    # The separator is passed because a field can be real under `:` and not under `~`: QL takes
    # `status:5xx` and has no `status~` at all, and painting `status~5..` as a field claimed a
    # regex match nobody performs (the term is dropped). One predicate, two operators, one truth.
    #
    # Nil (the default) keeps the old behaviour for a caller that has no such predicate, so a
    # backend opts in rather than being told what its vocabulary is.
    #
    # `shaped` is the second half of the same honesty, and the one the `known` predicate alone
    # cannot deliver: it takes the VALUE as well, and answers "is reading this token as a field
    # a reading of what was written at all?" (`field_shaped?`). Without it every bar painted
    # `http://acme.test/x` — a pasted URL, the commonest thing anyone drops into a proxy's
    # filter — in the same muted colour as `hsot:acme`, claiming a typo about a token the
    # backend free-texts BY DESIGN and `QL.fields_used` already reports as naming no field.
    # Nil keeps the old reading, so a backend opts in exactly as it does for `known`.
    def self.spans(query : String, seps : String = SEPS_FIELD_REGEX,
                   known : Proc(String, Char, Bool)? = nil,
                   shaped : Proc(String, Char, String, Bool)? = nil) : Array(Span)
      acc = [] of Span
      lex(query).each do |lexeme|
        case lexeme.tok
        when .l_paren?, .r_paren?
          acc << Span.new(lexeme.start, lexeme.size, SpanKind::Paren)
        when .and?, .or?, .not?
          acc << Span.new(lexeme.start, lexeme.size, SpanKind::Operator)
        else
          word_spans(query, lexeme, acc, seps, known, shaped)
        end
      end
      acc
    end

    # Index of the separator that makes `[from, to)` a field term, or nil for free text.
    # Needs at least one character of field name before it. Quote marks are skipped, not
    # honoured: the grammar strips them BEFORE any backend splits a token, so `"host:a"` compiles
    # exactly as `host:a` does (QL's spec pins that quoting is not an escape — see
    # `field_shaped?` there), and a highlighter that read the quote as "this is a phrase" painted
    # the one token as free text while the parser ran it as a field.
    private def self.field_sep(query : String, from : Int32, to : Int32, seps : String) : Int32?
      j = from
      named = false
      while j < to
        ch = query[j]
        if ch == '"'
          # not part of the name
        elsif seps.includes?(ch)
          return named ? j : nil
        else
          named = true
        end
        j += 1
      end
      nil
    end

    # Sub-classify one word: an optional `-`, an optional `field:`/`field~` prefix, then
    # the remainder with any quote marks called out.
    private def self.word_spans(query : String, lexeme : Lexeme, acc : Array(Span), seps : String,
                                known : Proc(String, Char, Bool)? = nil,
                                shaped : Proc(String, Char, String, Bool)? = nil) : Nil
      s = lexeme.start
      e = s + lexeme.size
      i = s
      # Ask the lexeme whether it negated rather than re-reading the `-` off the source:
      # re-deriving is how the colour drifts from the parse (`-"` looks negated but is a
      # literal dash; `"-a"` looks literal but used to negate).
      if lexeme.term.try(&.negate?)
        acc << Span.new(i, 1, SpanKind::Operator) # `-x` is `NOT x`; colour them alike
        i += 1
      end

      sep = field_sep(query, i, e, seps)
      real = false
      if sep
        # The name is matched case-INSENSITIVELY because `split_field` downcases before it
        # dispatches: `HOST:x` compiles, so it must not be painted as a typo. Quote marks are
        # dropped from the name the way the lexer drops them from `Term#text`.
        name = query[i...sep].delete('"').downcase
        value = query[(sep + 1)...e].delete('"')
        # Not field-shaped at all → the whole token is free text, and what looked like a
        # separator is part of it. Asked BEFORE `known`, so a backend is never consulted
        # about `http`; the tail below then paints the token Plain, `real` still false.
        if shaped.nil? || shaped.call(name, query[sep], value)
          real = known.nil? || known.call(name, query[sep])
          quoted_runs(query, i, sep + 1, real ? SpanKind::Field : SpanKind::UnknownField, acc)
          i = sep + 1
        end
      end

      # A value under an UNKNOWN field is not a value — the backend free-texts the whole token,
      # so painting `acme` as a value in `hsot:acme` would claim a match nobody will perform.
      quoted_runs(query, i, e, real ? SpanKind::Value : SpanKind::Plain, acc)
    end

    # Paint `[from, to)` as `kind`, calling out every `"` inside it as its own Quote span.
    private def self.quoted_runs(query : String, from : Int32, to : Int32, kind : SpanKind,
                                 acc : Array(Span)) : Nil
      run = from
      i = from
      while i < to
        if query[i] == '"'
          acc << Span.new(run, i - run, kind) if i > run
          acc << Span.new(i, 1, SpanKind::Quote)
          run = i + 1
        end
        i += 1
      end
      acc << Span.new(run, to - run, kind) if to > run
    end

    # --- Tab-completion support ----------------------------------------------

    # The token under the caret, split so a completion can splice in place. `prefix` is
    # the punctuation a candidate must carry over untouched — an opening `(`, then a `-`
    # negation — and `core` is what actually gets matched and replaced. `start`/`stop`
    # bound the whole token in the query. Shared by every filter bar so a leading paren
    # or a negation behaves the same wherever you type it.
    record Cursor, prefix : String, core : String, start : Int32, stop : Int32

    def self.token_at(query : String, cx : Int32) : Cursor
      cx = cx.clamp(0, query.size)
      s = cx
      while s > 0 && !query[s - 1].whitespace?
        s -= 1
      end
      e = cx
      while e < query.size && !query[e].whitespace?
        e += 1
      end
      token = query[s...e]
      i = 0
      while i < token.size && token[i] == '('
        i += 1
      end
      if i < token.size - 1 && token[i] == '-' # `-` negates only with more after it
        i += 1
      elsif token[i..].starts_with?("NOT(") # the fused keyword form `lex` reads as `NOT (`
        i += 3
      end
      # The parens a negation marker was fused to (`-(`, `NOT(`) are prefix as well: the lexer
      # opens a group there, so `-(ho` completes to `-(host:` rather than matching `(ho` to nothing.
      while i < token.size && token[i] == '('
        i += 1
      end
      Cursor.new(token[0...i], token[i..], s, e)
    end

    # Strip a half-typed opening quote off a value prefix, so `host:"exa` still
    # completes against `example.com`.
    def self.unquote_prefix(value : String) : String
      value.starts_with?('"') ? value[1..] : value
    end

    # Quote completed field values the lexer would split or treat as syntax.
    def self.quote(value : String) : String
      return value unless value.ends_with?(')') || value.each_char.any? { |ch| ch.whitespace? || ch == '"' }

      String.build do |io|
        quoted = false
        value.each_char do |ch|
          # Outside quotes, a backslash is literal even just before a quote.
          if ch == '\\'
            io << '"' if quoted
            quoted = false
          elsif !quoted
            io << '"'
            quoted = true
          end
          io << '\\' if ch == '"'
          io << ch
        end
        io << '"' if quoted
      end
    end

    # --- folding into a backend tree -----------------------------------------

    # Named for the operators rather than All/Any, both because it reads closer to the
    # query and because `op.any?` would collide with Enumerable#any? for every reader
    # (human and linter) of a `tree.children.any?` line right beside it.
    enum Op
      Leaf
      And
      Or
      Not
    end

    # A parsed query compiled to one backend's leaves — a SQL fragment + bound args
    # for QL, a pre-parsed predicate record for the in-memory filters. Building it once
    # at parse time keeps matching allocation-free, which the Intercept hold gate needs
    # (it evaluates one per in-flight message on the proxy path).
    class Tree(T)
      getter op : Op
      getter children : Array(Tree(T))

      def initialize(@op : Op, @leaf : T? = nil, @children : Array(Tree(T)) = [] of Tree(T))
      end

      # Only meaningful for Op::Leaf.
      def leaf : T
        @leaf.as(T)
      end

      # Every compiled leaf, left to right — for callers that INSPECT a query rather
      # than match with it (e.g. Probe asking whether status is constrained at all).
      def leaves : Array(T)
        acc = [] of T
        collect_leaves(acc)
        acc
      end

      protected def collect_leaves(acc : Array(T)) : Nil
        @op.leaf? ? (acc << leaf) : @children.each(&.collect_leaves(acc))
      end
    end

    # Fold a parsed tree into a backend tree. `leaf` compiles one Term and may return
    # nil to DROP it (a bad numeric, an empty value); a combinator left with no
    # surviving children drops in turn, so a query whose every term was dropped folds
    # to nil — which every backend already reads as "no constraint".
    def self.build(node : Node?, &leaf : Term -> T?) : Tree(T)? forall T
      node ? build_node(node, leaf) : nil
    end

    private def self.build_node(node : Node, leaf : Proc(Term, T?)) : Tree(T)? forall T
      case node
      when TermNode
        (v = leaf.call(node.term)) ? Tree(T).new(Op::Leaf, v) : nil
      when NotNode
        (c = build_node(node.child, leaf)) ? Tree(T).new(Op::Not, nil, [c]) : nil
      when AndNode, OrNode
        kids = [] of Tree(T)
        node.children.each { |child| (k = build_node(child, leaf)) && kids << k }
        return nil if kids.empty?
        return kids.first if kids.size == 1
        Tree(T).new(node.is_a?(AndNode) ? Op::And : Op::Or, nil, kids)
      end
    end
  end
end
