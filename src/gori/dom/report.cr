require "json"
require "../url"
require "../utf8"
require "./entry"
require "./origin_check"
require "./stack"

module Gori
  module Dom
    # Reads one report from the page script. The page can send anything here, so a wrong shape is
    # dropped and never raised, and every text is cut to a size a list and a row can hold.
    module Report
      MAX_ENTRIES =           200
      MAX_VALUE   =          4096
      MAX_URL     =          2048
      MAX_SOURCE  =            80
      MAX_HITS    = 1_000_000_i64
      MAX_ROUTES  =           200

      # One report: what the page did, and `routes`, the addresses it showed since `document` (the
      # path it was loaded from) without a request. Those are read by `PageRoutes.reported`.
      record Parsed, entries = [] of Entry, routes = [] of String, document = "" do
        def empty? : Bool
          entries.empty? && routes.empty?
        end
      end

      private SINK = /\A[A-Za-z][\w.]{0,39}\z/

      # What `body` says. `base` is the origin the report was sent to (`https://app.test`):
      # it, and not the page, says which host an entry belongs to. `tag_size` is the length of the
      # script tag, which moved the page's own code behind it on the same line.
      def self.parse(body : Bytes, base : String, tag_size : Int32 = 0) : Parsed
        entries = [] of Entry
        root = JSON.parse(whole(Utf8.scrub(body))).as_h? || return Parsed.new
        hook = Stack.frames(text(root, "t", MAX_VALUE)).first?
        frames = ->(item : Hash(String, JSON::Any)) { unshift(Stack.frames(text(item, "s", MAX_VALUE)), hook, tag_size) }
        each(root, "e") { |item| sink(item, base, frames.call(item)).try { |e| entries << e } }
        each(root, "l") { |item| listener(item, base, frames.call(item)).try { |e| entries << e } }
        Parsed.new(entries, routes(root), text(root, "d", MAX_URL))
      rescue JSON::ParseException | ArgumentError | OverflowError
        Parsed.new(entries || [] of Entry)
      end

      # One cut to size would be another address, so a longer one is left out.
      private def self.routes(root : Hash(String, JSON::Any)) : Array(String)
        items = root["r"]?.try(&.as_a?) || return [] of String
        items.first(MAX_ROUTES).compact_map(&.as_s?).select { |address| address.size <= MAX_URL }
      end

      # The frames with the columns the origin's page has. Nothing of the page's is inside the
      # script tag, so a frame past the hook's own on its line is behind the whole tag.
      private def self.unshift(frames : Array(Frame), hook : Frame?, tag_size : Int32) : Array(Frame)
        return frames unless hook
        frames.map do |f|
          moved = f.url == hook.url && f.line == hook.line && f.column > hook.column && f.column > tag_size
          moved ? f.copy_with(column: f.column - tag_size) : f
        end
      end

      # A value cut in the middle of a surrogate pair is written as a lone `\ud83d`, which the
      # JSON parser refuses, and the whole report with it.
      private def self.whole(text : String) : String
        return text unless text.includes?("\\u")
        text.gsub(LONE_SURROGATE) { "\\ufffd" }
      end

      # Every other escape is stepped over inside the pattern (`(*SKIP)(*FAIL)`), so a report full
      # of `\n` costs no match each.
      private LONE_SURROGATE = /\\(?:u[dD][89abAB][[:xdigit:]]{2}\\u[dD][c-fC-F][[:xdigit:]]{2}|[^u]|u(?![dD][89a-fA-F][[:xdigit:]]{2}))(*SKIP)(*FAIL)|\\u[dD][89a-fA-F][[:xdigit:]]{2}/

      private def self.each(root : Hash(String, JSON::Any), key : String, & : Hash(String, JSON::Any) ->) : Nil
        items = root[key]?.try(&.as_a?) || return
        items.first(MAX_ENTRIES).each { |item| item.as_h?.try { |h| yield h } }
      end

      private def self.sink(item : Hash(String, JSON::Any), base : String, frames : Array(Frame)) : Entry?
        name = text(item, "k", 40)
        return nil unless name.matches?(SINK)
        value = text(item, "v", MAX_VALUE)
        page, page_url = page(item, base)
        Entry.new(Kind::Sink, page, page_url, name, text(item, "f", MAX_SOURCE), location(frames), value,
          Math.max(count(item, "z"), value.size.to_i64), frames.join('\n'), "", "", Math.max(count(item, "n"), 1_i64))
      end

      private def self.listener(item : Hash(String, JSON::Any), base : String, frames : Array(Frame)) : Entry?
        source = text(item, "h", MAX_VALUE)
        return nil if source.blank?
        page, page_url = page(item, base)
        Entry.new(Kind::Listener, page, page_url, OriginCheck.classify(source), "", location(frames), source,
          source.size.to_i64, frames.join('\n'), text(item, "o", 512), text(item, "m", MAX_VALUE), count(item, "n"))
      end

      private def self.location(frames : Array(Frame)) : String
        frames.first?.try(&.location) || ""
      end

      # {the page without its query, the page as it was}, both on `base`.
      private def self.page(item : Hash(String, JSON::Any), base : String) : {String, String}
        path = Url.origin_path(text(item, "u", MAX_URL))
        path = "/" unless path.starts_with?('/')
        {"#{base}#{path.partition('#')[0].partition('?')[0]}", "#{base}#{path}"}
      end

      private def self.count(item : Hash(String, JSON::Any), key : String) : Int64
        (item[key]?.try(&.as_i64?) || 0_i64).clamp(0_i64, MAX_HITS)
      end

      private def self.text(item : Hash(String, JSON::Any), key : String, max : Int32) : String
        (item[key]?.try(&.as_s?) || "")[0, max]
      end
    end
  end
end
