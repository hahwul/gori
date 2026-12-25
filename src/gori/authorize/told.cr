require "json"
require "../ascii_bytes"
require "../utf8"
require "./content"
require "./envelope"
require "./markup"

module Gori
  module Authorize
    # What an answer tells of its own: a page without the site's footer, a JSON document without its
    # envelope's code, time and paging. A refusal is weighed by this, because the rest is in every
    # answer of the site and the smallest leak would pass for it.
    class Told
      # Cut to values, as `Content.values` does it.
      getter values = Set(Bytes).new
      # Of a page, the ones in text that is no link: links are a site's menu more than its page.
      getter plain = Set(Bytes).new
      # Whole: the strings and numbers of a JSON document that stand under a name no envelope has, the
      # texts of an XML one, and the mail addresses in anything.
      getter data = Set(String).new
      # An object with none of those: an error, a message, `{"loggedIn":false}`.
      getter? envelope = false

      JSON_MAX = 1024 * 1024

      # `body`: no more than `Content.window` of one.
      def initialize(body : Bytes)
        if body[0]?.in?(0x7b_u8, 0x5b_u8) # { [
          json(body) if body.size < JSON_MAX
        elsif Markup.page?(body)
          Content.xml?(body) ? xml(body) : page(body)
        end
        if @values.empty?
          @values = Content.values(body)
          Told.addresses(body, @data)
        end
        @plain = @values if @plain.empty?
      end

      # How many of `base`'s values that name something this answer holds, however long the baseline's
      # own answer is. In two documents each value of the data does. Anywhere else a mail address
      # or a number does: one of five digits, or two of four, such as the halves of a phone number.
      #
      # `asked`: the values of the URL, which a refusal repeats. `shown`: what to look for numbers in.
      def gives(base : Told, asked : Set(Bytes), shown : Set(Bytes) = @values) : Int32
        kept = data.count { |value| base.data.includes?(value) && !asked.includes?(value.to_slice) }
        return kept if kept > 0
        digits = shown.compact_map do |value|
          count = Told.digits(value)
          count if count >= FEW_DIGITS && base.values.includes?(value) && !asked.includes?(value)
        end
        digits.size > 1 || digits.any? { |count| count >= MANY_DIGITS } ? digits.size : 0
      end

      FEW_DIGITS  = 4
      MANY_DIGITS = 5

      # Is there a number in it that may be somebody's?
      def number? : Bool
        @values.any? { |value| Told.digits(value) >= FEW_DIGITS }
      end

      # How many digits a value has; none for the ones that are on any page: a year, a service number
      # (1588-1234), the middle of a time (`25T10`).
      protected def self.digits(value : Bytes) : Int32
        return 0 if value.size == 4 && value[0, 2].in?(COMMON)
        return 0 if value.size == 5 && value[2] == 0x54_u8 # T
        value.count(&.unsafe_chr.ascii_number?)
      end

      COMMON = {"15", "16", "18", "19", "20"}.map(&.to_slice)

      # The text of a page and what its forms are filled in with, one part after another.
      private class Page
        getter values = Set(Bytes).new
        getter plain = Set(Bytes).new
        getter data = Set(String).new

        def add(part : Markup::Part, bytes : Bytes, link : Bool) : Nil
          if part.tag?
            Content.filled(bytes).try { |value| Authorize.values(value, @values) }
          elsif part.text? || part.title?
            Authorize.values(bytes, @values)
            Authorize.values(bytes, @plain) if part.text? && !link
            Told.addresses(bytes, @data)
          end
        end

        def add(other : Page) : Nil
          @values.concat(other.values)
          @plain.concat(other.plain)
          @data.concat(other.data)
        end
      end

      # A page has footers in its articles and cards as well. The site's is the last one.
      private def page(body : Bytes) : Nil
        own, footer = Page.new, Page.new
        link = below = article = false
        Markup.each(body) do |part, bytes|
          if part.tag?
            link = Markup.named?(bytes, "<a".to_slice) || (link && !Markup.named?(bytes, "</a".to_slice))
            article = Markup.named?(bytes, "<article".to_slice) || (article && !Markup.named?(bytes, "</article".to_slice))
            if !below && !article && footer?(bytes)
              own.add(footer)
              footer = Page.new
              below = true
            end
            below = false if Markup.named?(bytes, "</footer".to_slice)
          end
          (below ? footer : own).add(part, bytes, link)
        end
        @values, @plain, @data = own.values, own.plain, own.data
      end

      # Every text of the document but a flag or a version.
      private def xml(body : Bytes) : Nil
        Markup.each(body) do |part, bytes|
          next if part.tag? || bytes.size < XML_TEXT_MIN
          text = Utf8.text(bytes).strip
          @data << text if text.bytesize >= XML_TEXT_MIN
        end
      end

      XML_TEXT_MIN = 4

      FOOTERS = [%( id="footer), %( id='footer), %( class="footer), %( class='footer), %( role="contentinfo")].map(&.to_slice)

      # Not a card's `card-footer`.
      private def footer?(tag : Bytes) : Bool
        Markup.named?(tag, "<footer".to_slice) || FOOTERS.any? { |mark| AsciiBytes.index_ci(tag, mark, 0) }
      end

      # The mail addresses in `text`, in lowercase.
      protected def self.addresses(text : Bytes, into : Set(String)) : Nil
        from = 0
        while at = text.index(0x40_u8, from) # @
          first = last = at
          while first > 0 && at - first < ADDRESS_SIDE && address?(text[first - 1])
            first -= 1
          end
          while last + 1 < text.size && last - at < ADDRESS_SIDE && address?(text[last + 1])
            last += 1
          end
          into << String.new(text[first..last]).downcase.rstrip('.') if first < at && text[at..last].includes?(0x2e_u8)
          from = at + 1
        end
      end

      ADDRESS_SIDE = 64

      private def self.address?(byte : UInt8) : Bool
        char = byte.unsafe_chr
        char.ascii_alphanumeric? || char.in?('.', '-', '_', '+')
      end

      # When, where, and which request: never the data.
      ABOUT = Set{"timestamp", "ts", "time", "servertime", "requestid", "traceid", "correlationid", "transactionid",
                  "path", "apiversion", "version", "service", "tenant", "app", "env", "extensions"}
      # A user's settings, which many share.
      SETTINGS = Set{"locale", "lang", "language", "timezone", "tz"}

      private def json(body : Bytes) : Nil
        root = JSON.parse(Utf8.text(body))
        return take(root) unless root.as_h?
        read(root)
        @envelope = @data.empty?
      rescue JSON::ParseException
        @values.clear
        @data.clear
      end

      private def read(value : JSON::Any) : Nil
        doc = Envelope.fields(value) || return
        failed = Envelope.failure?(doc)
        doc.each do |name, nested|
          field = Envelope.key(name)
          if about?(field, nested, failed)
            next
          elsif nested.as_h? && (Envelope::HEADERS.includes?(field) || Envelope::PAGING.includes?(field))
            read(nested)
          elsif said?(field, nested)
            cut(nested)
          elsif !Envelope::FIELDS.includes?(field) || nested.as_h?
            take(nested)
          end
        end
      end

      # A sentence or a state in a field of the envelope, or its list of errors. A code is no news.
      private def said?(field : String, value : JSON::Any) : Bool
        return Envelope::ERROR_KEYS.includes?(field) if value.as_h?
        Envelope::FIELDS.includes?(field) && (!value.as_a?.nil? || Envelope.state?(value.raw.to_s))
      end

      private def about?(field : String, value : JSON::Any, failed : Bool) : Bool
        ABOUT.includes?(field) || SETTINGS.includes?(field) || (failed && Envelope::PROBLEM.includes?(field)) ||
          (Envelope::PAGING.includes?(field) && Envelope.paging?(field, value))
      end

      private def take(value : JSON::Any) : Nil
        case raw = value.raw
        when Hash  then raw.each { |name, nested| take(nested) unless SETTINGS.includes?(Envelope.key(name)) }
        when Array then raw.each { |item| take(item) }
        when String, Int64, Float64
          cut(value)
          text = raw.to_s
          @data << text if text.bytesize > 1
        end
      end

      private def cut(value : JSON::Any) : Nil
        case raw = value.raw
        when Hash  then raw.each_value { |nested| cut(nested) }
        when Array then raw.each { |item| cut(item) }
        when String
          Authorize.values(raw.to_slice, @values)
          Told.addresses(raw.to_slice, @data)
        when Int64, Float64 then @values << raw.to_s.to_slice
        end
      end
    end
  end
end
