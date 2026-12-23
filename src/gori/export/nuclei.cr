require "json"
require "yaml"
require "./curl"
require "./escape"
require "../proxy/codec/content_decode"
require "../env"

module Gori
  module Export
    # One request and the response that proved a finding, written as a Nuclei template, so a CI
    # job or a team without gori can re-run the check (#2274). Export only: gori never runs or
    # loads a template.
    #
    # The request goes out in the `raw:` form with every byte as captured except two, and only
    # when they name the dialled target: the Host header's value becomes `{{Hostname}}`, and an
    # absolute-form request target's `scheme://authority` becomes `{{RootURL}}`. A Host that
    # disagrees with the target IS the request (a Host-header test), so it stays verbatim. The
    # head's CRLF line breaks are written as LF, which is how a raw block spells a line; the body
    # is verbatim. A request that cannot survive that (a bare CR or LF in the head, bytes that are
    # not UTF-8, which YAML cannot carry) is refused rather than sent differently (P7).
    module Nuclei
      record Meta,
        issue_id : Int64,
        title : String,
        severity : String,
        description : String = "",
        cvss_score : Float64? = nil,
        cvss_metrics : String? = nil

      # `lo == hi` is one code; a range comes from a retest `status:2xx` / `status:200-299`.
      record Status, lo : Int32, hi : Int32

      # What the template sends and what it judges. `target` is the dialled origin
      # (`scheme://host[:port]`); `word` is a string the issue already records, used only when
      # it occurs literally in the stored response. `framed` says the head is gori's h1-shaped
      # projection of HTTP/2 or HTTP/3 frames rather than bytes anyone sent.
      record Check,
        wire : String,
        target : String,
        status : Status,
        response_head : Bytes? = nil,
        response_body : Bytes? = nil,
        word : String? = nil,
        framed : Bool = false

      record Template, document : String, notes : Array(String)

      WORD_MIN = 4

      STATUS_ONLY_NOTE = "status-only: no word matcher, so this template matches on the status code alone"
      EXPRESSION_NOTE  = "the captured request contains {{, which nuclei evaluates as an expression; " \
                         "check it still sends the captured bytes"
      GENERIC_WORD_NOTE = "the retest's expected value is not used as a word matcher: shorter than " \
                          "#{WORD_MIN} characters, or a JSON boolean, null or number, matches almost any body"
      VERSION_NOTE = "captured over HTTP/2 or HTTP/3; the request line says HTTP/1.1, the version nuclei " \
                     "sends a raw request with"

      # The template, or the sentence saying why this request has none. `notes` are facts the
      # caller already knows (redaction, an omitted setup step); they lead the template's
      # comment and the returned notes alike.
      def self.render(meta : Meta, check : Check, notes : Array(String) = [] of String) : Template | String
        raw = raw_request(check.wire, check.target, check.framed)
        return raw if raw.is_a?(String)
        text, expression, downgraded = raw
        notes = notes.dup
        notes << EXPRESSION_NOTE if expression
        notes << VERSION_NOTE if downgraded
        word = word_matcher(check)
        notes << GENERIC_WORD_NOTE if (w = check.word.presence) && generic_word?(w)
        notes << STATUS_ONLY_NOTE unless word
        Template.new(header(meta, notes) + document(meta, text, check.status, word), notes)
      end

      # nuclei takes these lines out of a raw block wherever they stand, the body included (its
      # v3.4 does): `@Host: http://evil.test` in a captured body sends the request, cookies and
      # all, to evil.test.
      private ANNOTATION = /^@(?:Host:|tls-sni:|timeout:|once\b)/m

      # `{raw text, contains {{, version rewritten}` or the refusal.
      def self.raw_request(wire : String, target : String, framed : Bool = false) : {String, Bool, Bool} | String
        return "the request is not UTF-8 text, which a nuclei template cannot carry verbatim" unless wire.valid_encoding?
        unless crlf_terminated?(wire)
          return "the request head does not end in CRLF CRLF, and a raw block would send it as if it did"
        end
        head, body = Curl.split_message(wire)
        lines = Curl.split_lines(head)
        request_line = lines.first? || ""
        return "the evidence has no request line" if request_line.strip.empty?
        if why = Curl.request_line_refusal(request_line)
          return why
        end
        bare = head.gsub("\r\n", "")
        if bare.includes?('\r') || bare.includes?('\n')
          return "the request head has a bare CR or LF line break, which a raw block cannot keep apart from CRLF"
        end
        first, downgraded = h1_version(templated_request_line(request_line, target), framed)
        out = [first]
        out.concat(templated_headers(lines[1..], target))
        text = out.join("\n") + "\n\n" + body
        if line = text.match(ANNOTATION)
          return "the request has a line starting with #{line[0]}, which nuclei reads as its own annotation " \
                 "and not as part of the request"
        end
        {text, wire.includes?("{{"), downgraded}
      end

      # The blank line `split_message` strips is the one line break the bare CR/LF check below
      # never sees, and the raw block writes it back as CRLF CRLF.
      private def self.crlf_terminated?(wire : String) : Bool
        bytes = wire.to_slice
        off, width = Env.head_body_separator(bytes) || return false
        width == 4 && bytes[off, 4] == "\r\n\r\n".to_slice
      end

      # A framed capture's version token was never sent by anyone, and nuclei sends a raw block
      # over HTTP/1.1.
      private def self.h1_version(line : String, framed : Bool) : {String, Bool}
        parts = line.split(' ')
        return {line, false} unless framed && parts.size == 3 && parts[2].in?("HTTP/2", "HTTP/3")
        parts[2] = "HTTP/1.1"
        {parts.join(' '), true}
      end

      private def self.templated_request_line(line : String, target : String) : String
        parts = line.split(' ')
        req_target = parts[1]? || return line
        return line unless Url.absolute_form?(req_target)
        sep = req_target.index("://") || return line
        return line unless req_target[0, sep].downcase == target[0, target.index("://") || 0].downcase
        rest = req_target[(sep + 3)..]
        stop = rest.index(/[\/?#]/) || rest.size
        return line unless Curl.host_is_url_authority?(rest[0, stop], target)
        parts[1] = "{{RootURL}}#{rest[stop..]}"
        parts.join(' ')
      end

      # The header lines with gori's synthesized h2 markers and the browser's proxy-only
      # headers dropped (neither was sent to the target), their obs-fold continuations with
      # them, and a Host naming the target templated. A folded Host is left whole: templating
      # its first line would change a header the capture sent across two.
      private def self.templated_headers(lines : Array(String), target : String) : Array(String)
        out = [] of String
        dropping = false
        lines.each_with_index do |line, i|
          if line.starts_with?(' ') || line.starts_with?('\t')
            out << line unless dropping
            next
          end
          colon = line.index(':')
          name = colon ? line[0, colon].strip.downcase : ""
          dropping = Curl::MARKER_HEADERS.includes?(name) || Curl::PROXY_ONLY_HEADERS.includes?(name)
          next if dropping
          folded = lines[i + 1]?.try { |n| n.starts_with?(' ') || n.starts_with?('\t') }
          out << (name == "host" && colon && !folded ? templated_host(line, colon, target) : line)
        end
        out
      end

      private def self.templated_host(line : String, colon : Int32, target : String) : String
        value = line[(colon + 1)..]
        return line unless value == value.rstrip && Curl.host_is_url_authority?(value.strip, target)
        "#{line[0..colon]}#{value[0, value.size - value.lstrip.size]}{{Hostname}}"
      end

      # The word, when it is safe to match on and the stored response holds it: a word nuclei
      # would evaluate (`{{`) is not the recorded string any more.
      private def self.word_matcher(check : Check) : String?
        word = check.word.presence || return nil
        return nil unless word.valid_encoding? && !word.includes?("{{") && !generic_word?(word)
        body = check.response_body || return nil
        decoded, _ = Proxy::Codec::ContentDecode.decode(check.response_head, body)
        String.new(decoded || body).byte_index(word) ? word : nil
      end

      # `true`, `1`, `null`: a retest literal like these is a JSON value check, not a marker, and
      # as a bare word it would match nearly every response.
      private def self.generic_word?(word : String) : Bool
        return true if word.size < WORD_MIN
        value = JSON.parse(word).raw
        value.nil? || value.is_a?(Bool) || value.is_a?(Int64) || value.is_a?(Float64)
      rescue JSON::ParseException
        false
      end

      private def self.header(meta : Meta, notes : Array(String)) : String
        String.build do |io|
          io << "# Nuclei template exported by gori from issue #" << meta.issue_id << ".\n"
          io << "# Templated: the Host header and an absolute-form scheme://authority, when they name the\n"
          io << "# target. Head line breaks are LF here (CRLF on the wire); every other byte is as captured.\n"
          io << "# author is a placeholder.\n"
          notes.each { |n| io << "# note: " << Escape.comment(n) << '\n' }
        end
      end

      private def self.document(meta : Meta, raw : String, status : Status, word : String?) : String
        YAML.build do |y|
          y.mapping do
            y.scalar "id"
            y.scalar template_id(meta)
            y.scalar "info"
            info(y, meta)
            y.scalar "http"
            y.sequence do
              y.mapping do
                y.scalar "raw"
                y.sequence { y.scalar raw, style: raw_style(raw) }
                matchers(y, status, word)
              end
            end
          end
        end
      end

      private def self.info(y : YAML::Builder, meta : Meta) : Nil
        y.mapping do
          quoted(y, "name", meta.title.scrub.presence || "gori issue #{meta.issue_id}")
          quoted(y, "author", "gori")
          y.scalar "severity"
          y.scalar meta.severity
          desc = meta.description.scrub.strip
          quoted(y, "description", desc) unless desc.empty?
          cvss(y, meta)
          y.scalar "tags"
          y.scalar "gori"
        end
      end

      # `cvss-score` is a number to nuclei, so it is written plain, never quoted.
      private def self.cvss(y : YAML::Builder, meta : Meta) : Nil
        score = meta.cvss_score
        metrics = meta.cvss_metrics.try(&.scrub.strip.presence)
        return unless score || metrics
        y.scalar "classification"
        y.mapping do
          quoted(y, "cvss-metrics", metrics) if metrics
          if score
            y.scalar "cvss-score"
            y.scalar sprintf("%.1f", score)
          end
        end
      end

      private def self.matchers(y : YAML::Builder, status : Status, word : String?) : Nil
        if word
          y.scalar "matchers-condition"
          y.scalar "and"
        end
        y.scalar "matchers"
        y.sequence do
          status_matcher(y, status)
          if w = word
            y.mapping do
              y.scalar "type"
              y.scalar "word"
              y.scalar "part"
              y.scalar "body"
              y.scalar "words"
              y.sequence { y.scalar w, style: YAML::ScalarStyle::DOUBLE_QUOTED }
            end
          end
        end
      end

      private def self.status_matcher(y : YAML::Builder, status : Status) : Nil
        y.mapping do
          if status.lo == status.hi
            y.scalar "type"
            y.scalar "status"
            y.scalar "status"
            y.sequence { y.scalar status.lo }
          else
            y.scalar "type"
            y.scalar "dsl"
            y.scalar "dsl"
            y.sequence { y.scalar "status_code >= #{status.lo} && status_code <= #{status.hi}", style: YAML::ScalarStyle::DOUBLE_QUOTED }
          end
        end
      end

      private def self.quoted(y : YAML::Builder, key : String, value : String) : Nil
        y.scalar key
        y.scalar value, style: YAML::ScalarStyle::DOUBLE_QUOTED
      end

      # A literal block when every character reads the same to a YAML 1.1 and a 1.2 parser;
      # otherwise double-quoted, where libyaml escapes what a block cannot hold.
      private def self.raw_style(raw : String) : YAML::ScalarStyle
        plain = raw.each_char.all? do |c|
          c == '\n' || (c.ord >= 0x20 && c.ord != 0x7f && !c.in?('\u0085', '\u2028', '\u2029', '\uFEFF'))
        end
        plain ? YAML::ScalarStyle::LITERAL : YAML::ScalarStyle::DOUBLE_QUOTED
      end

      # `gori-issue-12-sql-injection-in-search`: nuclei accepts `[a-zA-Z0-9]+` runs joined by `-`
      # or `_`, so everything else in the title becomes a separator.
      def self.template_id(meta : Meta) : String
        slug = meta.title.scrub.downcase.gsub(/[^a-z0-9]+/, "-").strip('-')
        slug = slug[0, 48].rstrip('-')
        slug.empty? ? "gori-issue-#{meta.issue_id}" : "gori-issue-#{meta.issue_id}-#{slug}"
      end
    end
  end
end
