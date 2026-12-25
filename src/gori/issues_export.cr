require "json"
require "./store"
require "./links"
require "./utf8"
require "./markdown"
require "./proxy/codec/content_decode"
require "./redact/wire"
require "./redact/headers"
require "./issues_export/sarif" # Export.sarif — the SARIF 2.1.0 sibling of .markdown/.json
require "./issues_export/nuclei"

module Gori
  module Issues
    # Serialises issues to a Markdown report or JSON. Extracted from the TUI's
    # IssuesController so the in-app export verb and `gori run issues` share one
    # source of truth. Pure: takes the issues + the store (to resolve linked flow
    # evidence) + the project name; returns a String.
    module Export
      # Per-side cap on evidence bytes embedded in the Markdown report.
      EVIDENCE_CAP = 64 * 1024

      private SOURCE_TRUNCATION_NOTE = "[… body truncated or omitted before export …]"

      private def self.each_issue(issues : Array(Store::Issue), store : Store?, &) : Nil
        if store && issues.size > 1
          store.each_issue_with_relations(issues) { |issue, related| yield issue, related }
        else
          issues.each { |issue| yield issue, nil }
        end
      end

      # `matcher` is the project's redaction profile (`Redact::Policy.ambient`): the report embeds
      # each linked flow's request and response, and a shared report is the export that profile
      # exists for — `show`, History and MCP already sanitize the same bodies through it.
      # `flow_loader` lets a caller bound and project evidence before rendering and flag any
      # additional truncation. Without it, the flags describe the original stored capture.
      def self.markdown(issues : Array(Store::Issue), store : Store, project_name : String,
                        matcher : Redact::Matcher? = nil,
                        flow_loader : Proc(Int64, Store::FlowDetail?)? = nil, *, include_sensitive : Bool = false) : String
        String.build do |io|
          io << "# Issues — " << Markdown.escape(project_name) << "\n\n"
          io << "_" << issues.size << " issues · exported " << Time.local.to_s("%Y-%m-%d %H:%M") << "_\n"
          first_copy = nil
          each_issue(issues, store) do |f, related|
            id = append_stored_issue(io, f, store, matcher, flow_loader, include_sensitive, related)
            first_copy ||= id
          end
          append_evidence_hint(io, first_copy)
        end
      end

      # ONE issue's block, exactly as `markdown` writes it into the report: `gori run issues show`.
      def self.issue_markdown(f : Store::Issue, store : Store, matcher : Redact::Matcher? = nil) : String
        String.build do |io|
          first_copy = append_stored_issue(io, f, store, matcher)
          append_evidence_hint(io, first_copy)
        end
      end

      private def self.append_stored_issue(io : String::Builder, f : Store::Issue, store : Store,
                                           matcher : Redact::Matcher?, flow_loader : Proc(Int64, Store::FlowDetail?)? = nil,
                                           include_sensitive : Bool = false, related : Store::IssueRelations? = nil) : Int64?
        flow = f.flow_id.try { |fid| flow_loader ? flow_loader.call(fid) : store.get_flow(fid) }
        flow = Redact::Wire.flow(flow, matcher)[0] if flow && matcher
        frozen = related.try(&.evidence) || store.issue_evidence(f.id)
        append_issue(io, f, resolve_issue_links(f, store, flow, include_sensitive, related), frozen)
        if flow
          append_evidence(io, "Request", flow.request_head, flow.request_body, flow.request_body_truncated?, include_sensitive)
          append_evidence(io, "Response", flow.response_head, flow.response_body, flow.response_body_truncated?, include_sensitive)
        end
        frozen.first?.try(&.id)
      end

      private def self.append_evidence_hint(io : String::Builder, first_copy : Int64?) : Nil
        return unless first_copy
        io << "\nOpen a frozen copy by its evidence ID in the same project, e.g. `gori run evidence show #{first_copy}`.\n"
      end

      # The Markdown for ONE issue, heading included — the body of `markdown`'s loop, split out
      # because the SARIF exporter puts this same block in each result's `message.markdown`, so a
      # dashboard renders exactly what the operator already reads in the TUI's report. The leading
      # "\n" separates the blocks, exactly as it did inside the loop.
      #
      # The caller supplies resolved links so SARIF can reuse them for its property bag.
      # Only the Markdown report appends evidence fences; SARIF emits the exchange in
      # webRequest/webResponse.
      #
      # `frozen` (#1038) arrives pre-fetched by the caller that has the store.
      # SARIF leaves it empty because the result already carries the exchange as
      # webRequest/webResponse. Hashes of omitted copies would have nothing to check against.
      private def self.append_issue(io : String::Builder, f : Store::Issue, resolved_links : Array(Links::Resolved),
                                    frozen : Array(Store::IssueEvidenceMeta) = [] of Store::IssueEvidenceMeta) : Nil
        io << "\n## [" << f.severity.label << "] " << Markdown.escape(f.title) << "\n\n"
        io << "- **Severity:** " << f.severity.label << "\n"
        if cvss = f.cvss
          score = f.cvss_score
          io << "- **CVSS:** " << (score ? sprintf("%.1f", score) : Markdown.exact(cvss))
          io << " (" << Markdown.exact(cvss) << ")" if f.cvss_vector? && score
          io << "\n"
        end
        io << "- **Status:** " << f.status.label << "\n"
        io << "- **Host:** " << (f.host.try { |h| Markdown.exact(h).presence } || "—") << "\n"
        # No `- **Flow:**` bullet. The primary flow is the FIRST entry of the Related list
        # below — `resolve_issue_links` puts it there, exactly once, and synthesises it when
        # the link row is missing — because a report reader asking "what backs this finding"
        # was being answered twice, in two spellings, one of them above the list of the other.
        # The request/response fences further down still come from this flow: they are the
        # report's evidence, and which row they belong to is the first one.
        append_related_links(io, resolved_links)
        append_frozen_evidence(io, frozen)
        # notes is multi-line by design (free text) — scrub_controls fixes invalid UTF-8
        # AND strips terminal escape sequences (ESC/BEL/OSC/CSI) so a notes value carrying
        # an OSC "set window title" can't drive a TTY when the report is printed/`cat`d,
        # yet keeps its newlines (unlike one_line, which would flatten title/host to a line).
        io << "\n" << demote_note_headings(scrub_controls(f.notes)) << "\n" unless f.notes.strip.empty?
      end

      # An issue's related workbench entities, resolved for display, PRIMARY FLOW FIRST. One
      # place, because both Markdown (`append_related_links`) and SARIF (a `gori/links`
      # property bag) need the same list and reading it twice per issue is two round-trips for
      # one answer.
      #
      # `Links.issue_links`, where this used to call `dedupe_issue_flow`: the primary flow was
      # taken OUT of the list because it had a bullet of its own above it, and now it leads the
      # list instead. Same count either way — the flow appears exactly once — so a reader
      # parsing `### Related` sees one more entry and no duplicate.
      protected def self.resolve_issue_links(f : Store::Issue, store : Store, flow : Store::FlowDetail?,
                                             include_sensitive : Bool, related : Store::IssueRelations? = nil) : Array(Links::Resolved)
        links = issue_links(f, store, related)
        links.map do |link|
          resolved = Links.resolve(store, link)
          if !include_sensitive && link.ref_kind.flow?
            head = flow && flow.row.id == link.ref_id ? flow.request_head : store.request_head(link.ref_id)
            if head && Redact.credential_start_line?(head, resolved.url, resolved.label)
              next Links::Resolved.new(link, link.ref_kind.tag, "request line redacted", "flow ##{link.ref_id}")
            end
          end
          resolved
        end
      end

      private def self.issue_links(f : Store::Issue, store : Store, related : Store::IssueRelations?) : Array(Store::EntityLink)
        links = related.try(&.links) || store.list_links(Store::LinkOwnerKind::Issue, f.id)
        Links.issue_links(links, f)
      end

      def self.json(issues : Array(Store::Issue), store : Store? = nil) : String
        # Most bytes are notes. Allow for the fixed fields and cap the initial
        # allocation as in CLI::Output.notes_array_json. Escapes and links can grow it.
        size = issues.sum(0_i64) { |f| f.notes.bytesize.to_i64 + 256 }
        String.build(size.clamp(64, 32 * 1024 * 1024).to_i) do |io|
          JSON.build(io) do |j|
            j.array do
              each_issue(issues, store) { |f, related| issue_object(j, f, store, related) }
            end
          end
        end
      end

      # ONE issue as a standalone object: the element `json` puts in its array, for
      # `gori run issues create --format json` (#1117). Both go through `issue_object`, so a
      # script that files an issue and later lists it reads one shape, not two that drift.
      def self.issue_json(f : Store::Issue, store : Store? = nil) : String
        JSON.build { |j| issue_object(j, f, store) }
      end

      def self.issue_object(j : JSON::Builder, f : Store::Issue, store : Store?, related : Store::IssueRelations? = nil) : Nil
        j.object do
          j.field "id", f.id
          # title/host: normalise with one_line (scrub + collapse control chars) — they're
          # semantically single-line fields, so a raw newline is worth collapsing even though
          # JSON itself would tolerate it verbatim (an MCP tool response IS this same JSON
          # shape, and a client rendering "title" inline shouldn't see it split mid-string).
          j.field "title", one_line(f.title)
          j.field "severity", f.severity.label
          j.field "status", f.status.label
          j.field "cvss", f.cvss.try { |c| one_line(c) }
          j.field "cvss_score", f.cvss_score
          j.field "host", f.host.try { |h| one_line(h).presence }
          # KEPT for compatibility, and it is the same fact as `links[0]`: the flow the
          # issue was filed from is the first entry of `links` below. Readers that only
          # know this field keep working; readers that want everything backing the issue
          # read one array instead of a field plus an array.
          j.field "flow_id", f.flow_id
          j.field "created_at", f.created_at
          j.field "updated_at", f.updated_at
          # notes is multi-line BY DESIGN (free-text) — only the encoding-safety half of
          # one_line applies; collapsing its newlines would mangle a legitimate multi-line note.
          # Unscrubbed, a raw invalid byte breaks the JSON's UTF-8 contract.
          j.field "notes", Utf8.subject(f.notes)
          j.field "links" do
            j.array { append_links_json(j, f, store, related: related) }
          end
          j.field "evidence" do
            j.array { append_evidence_json(j, f, store, related: related) }
          end
        end
      end

      # Terminal-safety sibling of `one_line`: neutralize the control characters a TTY would
      # interpret as escape sequences — ESC (0x1B), BEL (0x07), the CSI/OSC introducers, and
      # every other C0/C1 control — while PRESERVING newlines and tabs so a multi-line value
      # (an issue's free-text `notes`, a note body) keeps its structure. Stripping the control
      # BYTES defangs OSC/CSI sequences without modelling the full grammar: an OSC "set window
      # title" or OSC 52 clipboard-write can no longer reach the terminal. Use this for text
      # printed to STDOUT/a TTY — unlike one_line it does NOT collapse to a single line, and
      # unlike a bare `scrub` it does NOT leave ESC/BEL intact.
      def self.scrub_controls(s : String) : String
        # The same reader as String#scrub. Copy unchanged runs only when there is a
        # control to drop or a malformed byte to replace. Keep Unicode's control?
        # verdict for format characters and private-use code points too.
        reader = Char::Reader.new(s)
        result = nil
        from = 0
        while reader.has_next?
          ch = reader.current_char
          if reader.error || (ch.control? && ch != '\n' && ch != '\t')
            io = result ||= String::Builder.new(s.bytesize)
            io.write s.to_slice[from, reader.pos - from]
            io << Char::REPLACEMENT if reader.error
            from = reader.pos + reader.current_char_width
          end
          reader.next_char
        end
        return s unless result
        result.write s.to_slice[from..]
        result.to_s
      end

      NOTE_HEADING = /\A( {0,3})(\#{1,6})(?=[ \t\r\n]|\z)/
      # A backtick fence's info string cannot contain backticks. Tilde fences allow them.
      NOTE_FENCE      = /\A {0,3}(`{3,}(?=[^`\r\n]*\r?\n?\z)|~{3,})/
      NOTE_HTML_START = /\A {0,3}</
      NOTE_LIST_ITEM  = /\A {0,3}(?:[-+*]|[0-9]{1,9}[.)])(?=[ \t\r\n]|\z)/

      # An issue's notes sit under its `##` heading, so a `## Repro` in them read as the next
      # issue. Every ATX heading outside a code fence goes three levels down (capped at `######`),
      # so even a `#` lands below the issue's `###` sections. Setext headings, and headings inside
      # a blockquote or list item, are left as typed. Close an unfinished top-level fence at
      # the end of the notes so the following evidence and issue sections remain outside it.
      def self.demote_note_headings(notes : String) : String
        fence = nil.as(String?)
        opener_line = 0
        line_number = -1
        start = copied = 0
        String.build(notes.bytesize + 64) do |io|
          while start < notes.bytesize
            stop = notes.byte_index('\n', start).try(&.+(1)) || notes.bytesize
            line_number += 1
            if note_marker_at?(notes, start)
              line = notes.byte_slice(start, stop - start)
              if m = line.match(NOTE_FENCE)
                mark = m[1]
                if fence.nil?
                  fence = m[0]
                  opener_line = line_number
                elsif mark.starts_with?(fence.lstrip(' ')) && m.post_match.strip(" \t\r\n").empty?
                  # A closing fence carries no info string; "```python" inside a block is content.
                  fence = nil
                end
              elsif fence.nil? && (m = line.match(NOTE_HEADING))
                io.write(notes.to_slice[copied, start - copied])
                io << m[1] << "#" * Math.min(m[2].size + 3, 6) << m.post_match
                copied = stop
              end
            end
            start = stop
          end
          io.write(notes.to_slice[copied..])
          close_note_fence(io, notes, fence, opener_line) if fence
        end
      end

      # Whether the line starting at `at` can be a fence or a heading at all: no other line of
      # a long writeup needs a copy and two patterns run over it.
      private def self.note_marker_at?(notes : String, at : Int32) : Bool
        3.times { at += 1 if notes.byte_at?(at) == 0x20_u8 }
        (b = notes.byte_at?(at)) ? b.in?(0x23_u8, 0x60_u8, 0x7e_u8) : false
      end

      private def self.close_note_fence(io : String::Builder, notes : String, fence : String, opener_line : Int32) : Nil
        # A fence-like line inside raw HTML can be literal text. A list can also close its own
        # fence when the container ends. Adding a fence at EOF in either case could open a new
        # block, so only repair candidates with an unambiguous top-level start.
        indented_for_list = fence.starts_with?("  ")
        prefix = notes.each_line.first(opener_line)
        return if prefix.any? { |line| line.matches?(NOTE_HTML_START) || (indented_for_list && line.matches?(NOTE_LIST_ITEM)) }
        io << '\n' unless notes.ends_with?('\n')
        io << fence
      end

      # A captured value on one line, for the text and JSON exports. Shared with
      # `gori run issues --format text`. In Markdown it goes through `Markdown.escape` or
      # `Markdown.exact`, which also keep it from being markup.
      def self.one_line(s : String) : String
        Markdown.one_line(s)
      end

      private def self.append_related_links(io : String::Builder, resolved : Array(Links::Resolved)) : Nil
        return if resolved.empty?
        io << "\n### Related\n\n"
        resolved.each do |res|
          io << "- **" << res.tag << "** " << Markdown.exact(res.url)
          io << " — " << Markdown.escape(res.label)
          io << " (stale)" if res.stale?
          io << "\n"
        end
      end

      # The issue's frozen copies (#1038) as PROVENANCE — source, moment, shape, hashes — and
      # never the bytes. A report says what the evidence was and how to verify a raw export
      # of it against the hash; the bytes themselves leave the project only by an explicit
      # raw export, which is what "raw export remains explicit" means.
      private def self.append_frozen_evidence(io : String::Builder, metas : Array(Store::IssueEvidenceMeta)) : Nil
        return if metas.empty?
        io << "\n### Frozen evidence\n\n"
        metas.each do |m|
          io << "- **evidence #" << m.id << "** " << Markdown.exact(m.method) << " " << Markdown.exact(m.url)
          io << " — " << m.source_label << " · " << Gori::LocalTime.utc(m.created_at, "%Y-%m-%d %H:%M:%S UTC")
          io << " · " << Evidence.outcome(m)
          io << " · " << m.bytes << " bytes"
          io << " · sha256 req " << m.request_sha256
          io << " res " << (m.response_sha256 || "—")
          io << " (truncated at capture)" if m.request_truncated? || m.response_truncated?
          io << "\n"
        end
      end

      # The JSON twin of `append_frozen_evidence`: one object per copy, provenance and hashes,
      # no bytes. `error` and `url` are captured text and go through `one_line` like every
      # other captured string in this array's parent object.
      # `cap`: emit only the first `cap` copies (MCP's reply budget); the export passes none.
      # Returns how many there are in all, so a capped caller can say what it left out.
      def self.append_evidence_json(j : JSON::Builder, f : Store::Issue, store : Store?,
                                    cap : Int32? = nil, *, related : Store::IssueRelations? = nil) : Int32
        return 0 unless store
        metas = related.try(&.evidence) || store.issue_evidence(f.id)
        (cap ? metas.first(cap) : metas).each { |m| j.object { evidence_fields(j, m) } }
        metas.size
      end

      # ONE copy's provenance fields — the object the JSON export, MCP `get_issue` /
      # `list_evidence` / `get_evidence` and `gori run evidence --format json` all emit, so a
      # reader that learned the shape from one surface can read it off another. `one_line`
      # on the four captured strings, like the title/host fields beside them.
      def self.evidence_fields(j : JSON::Builder, m : Store::IssueEvidenceMeta) : Nil
        j.field "id", m.id
        # `issue_ids`, never a singular `issue_id`: membership is many-to-many (#1039), and
        # a "the" issue picked out of N would read as this copy's owner even inside
        # `get_issue`'s own array, where it may name a DIFFERENT issue. An empty array is a
        # snapshot deliberately kept without a finding.
        j.field "issue_ids", m.issue_ids
        j.field "source_kind", m.source_kind.label
        j.field "source_id", m.source_id
        j.field "source_detached", true if m.source_detached?
        j.field "frozen_at", m.created_at
        j.field "method", one_line(m.method)
        j.field "url", one_line(m.url)
        j.field "protocol", m.protocol.try { |p| one_line(p) }
        j.field "status", m.status
        j.field "duration_us", m.duration_us
        j.field "error", m.error.try { |e| one_line(e) }
        j.field "request_truncated", m.request_truncated?
        j.field "response_truncated", m.response_truncated?
        j.field "request_sha256", m.request_sha256
        j.field "response_sha256", m.response_sha256
        j.field "bytes", m.bytes
      end

      # The `links` array of the JSON export and of MCP `get_issue` / `list_issues`. The
      # PRIMARY flow leads it and appears exactly once (`Links.issue_links`); `flow_id` stays
      # on the object beside it, which is the compat spelling of the same fact — the first
      # entry of this array.
      # `cap` and the return value as `append_evidence_json`'s; only the emitted links resolve.
      def self.append_links_json(j : JSON::Builder, f : Store::Issue, store : Store?,
                                 cap : Int32? = nil, *, related : Store::IssueRelations? = nil) : Int32
        return 0 unless store
        links = issue_links(f, store, related)
        Links.resolve_all(store, cap ? links.first(cap) : links).each do |res|
          j.object do
            # `id` and `ref_kind` are the names `gori run links` and MCP `list_links` use for
            # the same row; `kind` stays for existing readers (#1685). A synthesised seed flow
            # has `id` 0 (`Links.issue_links`).
            j.field "id", res.link.id
            j.field "kind", res.link.ref_kind.label
            j.field "ref_kind", res.link.ref_kind.label
            j.field "ref_id", res.link.ref_id
            # `one_line`, exactly like the title/host fields of the object this array sits in —
            # and like `append_related_links`, the Markdown sibling twenty lines up, which has
            # always one_line'd this same pair. Both values are built from CAPTURED bytes
            # (`Links.resolve_flow` composes them from the flow's method/host/target, which
            # `Codec::Http1.parse_request_head` builds with a plain `String.new` over the wire),
            # so an h2 `:path` carrying a raw 0x80 landed here verbatim: `Export.json` returned a
            # string whose `valid_encoding?` was FALSE, and `Serialize.issue` — which delegates
            # this array — put that byte on a JSON-RPC line, breaking the WHOLE response for a
            # strict client. That is the very gap `Serialize.issue`'s own comment claims to close
            # for title/host/notes one field earlier, and `Serialize.text`'s contract ("every
            # string that ORIGINATED OUTSIDE gori must pass through here before it reaches
            # JSON::Builder") names as mandatory.
            j.field "url", one_line(res.url)
            j.field "label", one_line(res.label)
            j.field "stale", res.stale?
          end
        end
        links.size
      end

      # The displayable view of ONE captured body, and the single place the evidence rules live:
      # de-chunk + inflate Content-Encoding, cap at EVIDENCE_CAP, cut on a codepoint boundary,
      # and DROP a body whose readable prefix isn't valid UTF-8 rather than emit mojibake. Shared
      # by the Markdown report (which fences `text` and prints a note for `binary?`) and the SARIF
      # exporter (which puts `text` in the result's webRequest/webResponse body), so the two can
      # never disagree about what a body says or how much of it survived.
      #
      # `size` is the DECODED byte count — what the note reports — not the stored wire size.
      record BodyEvidence, text : String?, size : Int32, truncated : Bool do
        # A body that was there but could not be shown, as opposed to no body at all. The two
        # differ in the report: one prints "[binary body omitted, N bytes]", the other nothing.
        def binary? : Bool
          text.nil? && size > 0
        end

        def truncated? : Bool
          truncated
        end
      end

      private def self.body_evidence(head : Bytes, body : Bytes?) : BodyEvidence
        return BodyEvidence.new(nil, 0, false) if body.nil? || body.empty?
        # De-chunk + inflate Content-Encoding for display, mirroring `gori run show` and the
        # TUI detail view — otherwise a chunked body embeds its wire-format chunk framing
        # verbatim, and a gzip/br/deflate body (the common case for real HTTPS traffic) fails
        # the valid-UTF-8 check below and gets dropped as "binary", silently discarding the
        # evidence a shared report exists to preserve.
        decoded, _ = Proxy::Codec::ContentDecode.decode(head, body)
        display_body = decoded || body
        truncated = display_body.size > EVIDENCE_CAP
        # Decide text-vs-binary on the readable PREFIX (≤ cap), not the whole body: a body
        # that is valid text up to the cap but has a stray byte deeper still shows its
        # readable prefix. But back the cut off to a UTF-8 codepoint boundary first, so a
        # multi-byte char split at exactly `cap` isn't misread as binary.
        slice = truncated ? Utf8.trim_incomplete_end(display_body[0, EVIDENCE_CAP]) : display_body
        text = String.new(slice)
        BodyEvidence.new(text.valid_encoding? ? text : nil, display_body.size, truncated)
      end

      private def self.append_evidence(io : String::Builder, label : String, head : Bytes?, body : Bytes?, source_cut : Bool, include_sensitive : Bool) : Nil
        return if head.nil? || head.empty?
        cap = EVIDENCE_CAP
        # Build the embedded request/response text first, THEN pick a fence longer
        # than any backtick run inside it. Bodies are fully attacker-controlled
        # (proxied traffic), so a bare ``` line in a body would otherwise close the
        # ```http fence early and inject live Markdown/HTML into the shared report.
        content = String.build do |c|
          # HEAD: headers are text but can carry stray non-UTF-8 (obs-text) bytes —
          # scrub them so the report stays valid UTF-8; cap it like the body. rstrip
          # the header block's trailing CRLF CRLF so a single blank line (added
          # below) sits between headers and body instead of a stack of empty lines.
          hslice = head.size > cap ? head[0, cap] : head
          projected = Redact.redact_head(String.new(hslice), include_sensitive, truncated: head.size > cap)
          c << projected.byte_slice(0, cap).scrub.rstrip
          size = {head.size, projected.bytesize}.max # placeholders can expand a short cookie field
          c << "\n\n[… headers truncated, #{size} bytes total …]" if size > cap
          ev = body_evidence(head, body)
          if text = ev.text
            c << "\n\n" << text
            c << "\n\n[… body truncated, #{ev.size} bytes total …]" if ev.truncated?
          elsif ev.binary?
            c << "\n\n[binary body omitted, #{ev.size} bytes]"
          end
          c << "\n\n" << SOURCE_TRUNCATION_NOTE if source_cut
        end
        fence = Markdown.fence(content)
        io << "\n### " << label << "\n\n" << fence << "http\n"
        io << content << "\n" << fence << "\n"
      end
    end
  end
end
