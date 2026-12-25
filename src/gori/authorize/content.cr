require "json"
require "../utf8"
require "./markup"

module Gori
  module Authorize
    # The runs of letters, digits, `_` and non-ASCII bytes in `text`, as slices of it: the values
    # two answers are compared by.
    def self.values(text : Bytes, into : Set(Bytes) = Set(Bytes).new) : Set(Bytes)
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
      into
    end

    # What a body tells its reader, apart from the markup or the keys around it.
    module Content
      BINARY_WINDOW = 4096

      # Not text: an image, an archive, a protobuf message. Its runs of letters are noise.
      def self.binary?(body : Bytes) : Bool
        body[0, {body.size, BINARY_WINDOW}.min].includes?(0_u8)
      end

      # As much of a body as is cut into values: a larger one has shown what it is by then, and each
      # value of it costs memory.
      WINDOW = 1024 * 1024

      def self.window(body : Bytes) : Bytes
        body[0, {body.size, WINDOW}.min]
      end

      # The values in the text of a page, in the strings and numbers of a JSON document, or in any
      # other text.
      def self.values(body : Bytes) : Set(Bytes)
        found = Set(Bytes).new
        return found if binary?(body)
        case body.find { |b| !AsciiBytes.whitespace?(b) && b < 0x80_u8 }
        when 0x3c_u8 # <
          xml?(body) ? xml_values(body, found) : page_values(body, found)
        when 0x7b_u8, 0x5b_u8 # { [
          json_values(body, found)
        else
          Authorize.values(body, found)
        end
        found
      end

      # What a page hands to its scripts instead of showing it: the values in them and in `data-`
      # attributes.
      def self.unseen(body : Bytes) : Set(Bytes)
        found = Set(Bytes).new
        return found unless Markup.page?(body)
        Markup.each(body) do |part, bytes|
          Authorize.values(bytes, found) if part.script? || (part.tag? && AsciiBytes.index(bytes, " data-".to_slice))
        end
        found
      end

      XML_WINDOW = 1024

      # One of these is near the start of any page, or fragment of one.
      HTML = {"<html", "<head", "<body", "<div", "<p", "<h1", "<h2", "<h3", "<table", "<tr", "<ul", "<li", "<form",
              "<script", "<style", "<link", "<meta", "<span", "<section", "<main", "<a", "<input"}.map(&.to_slice)

      # A record in XML is in its attributes as often as in its text.
      def self.xml?(body : Bytes) : Bool
        start = body[0, {body.size, XML_WINDOW}.min]
        HTML.none? { |tag| tag?(start, tag) }
      end

      # `<p>`, and no `<price>` or `<p:order>`.
      private def self.tag?(text : Bytes, name : Bytes) : Bool
        from = 0
        while at = AsciiBytes.index_ci(text, name, from)
          from = at + name.size
          char = text[from]?.try(&.unsafe_chr) || return true
          return true unless char.ascii_alphanumeric? || char.in?(':', '-', '_', '.')
        end
        false
      end

      private def self.xml_values(body : Bytes, found : Set(Bytes)) : Nil
        Markup.each(body) do |part, bytes|
          if !part.tag? || bytes[1]? == 0x21_u8 # <![CDATA[
            Authorize.values(bytes, found)
          elsif bytes[1]? != 0x3f_u8 # <?xml
            quoted(bytes) { |value| Authorize.values(value, found) }
          end
        end
      end

      # Each attribute's value in `tag`, a namespace aside.
      private def self.quoted(tag : Bytes, & : Bytes ->) : Nil
        from = 0
        while open = tag.index(from) { |b| b == 0x22_u8 || b == 0x27_u8 } # " '
          upto = tag.index(tag[open], open + 1) || return
          yield tag[open + 1...upto] unless AsciiBytes.index(tag[from...open], "xmlns".to_slice)
          from = upto + 1
        end
      end

      # The text of a page and what its forms are filled in with.
      private def self.page_values(body : Bytes, found : Set(Bytes)) : Nil
        Markup.each(body) do |part, bytes|
          if part.text? || part.title?
            Authorize.values(bytes, found)
          elsif part.tag?
            value = Markup.named?(bytes, "<meta".to_slice) ? attribute(bytes, "content=".to_slice) : filled(bytes)
            Authorize.values(value, found) if value
          end
        end
      end

      # What a tag of a form is filled in with.
      def self.filled(tag : Bytes) : Bytes?
        attribute(tag, "value=".to_slice) if FILLED.any? { |name| Markup.named?(tag, name) }
      end

      FILLED = {"<input".to_slice, "<option".to_slice}

      private def self.attribute(tag : Bytes, name : Bytes) : Bytes?
        from = (AsciiBytes.index_ci(tag, name, 0) || return nil) + name.size
        quote = tag[from]? || return nil
        if quote.in?(0x22_u8, 0x27_u8) # " '
          from += 1
          upto = tag.index(quote, from)
        else
          upto = tag.index(0x20_u8, from)
        end
        tag[from, (upto || tag.size) - from]
      end

      # A denial page is short, and a long one says it near the top.
      TEXT_WINDOW = 64 * 1024

      # The text of a page, title included, one run a line; any other text as it is.
      def self.text(body : Bytes) : String
        return "" if binary?(body)
        return Utf8.text(body[0, {body.size, TEXT_WINDOW}.min]) unless Markup.page?(body)
        found = IO::Memory.new
        Markup.each(body) do |part, bytes|
          next unless (part.text? || part.title?) && !bytes.all? { |b| AsciiBytes.whitespace?(b) }
          found.write(bytes)
          found << '\n'
          break if found.bytesize > TEXT_WINDOW
        end
        Utf8.text(found.to_slice)
      end

      # A JSON document with the keys of every object in order and no spacing, so that two
      # spellings of it compare place by place. nil for anything else.
      def self.sorted_json(body : Bytes) : Bytes?
        value = JSON.parse(String.new(body))
        JSON.build { |json| write_sorted(value, json) }.to_slice
      rescue JSON::ParseException | JSON::Error
        nil
      end

      private def self.write_sorted(value : JSON::Any, json : JSON::Builder) : Nil
        case raw = value.raw
        when Hash
          json.object do
            raw.keys.sort!.each { |key| json.field(key) { write_sorted(raw[key], json) } }
          end
        when Array
          json.array { raw.each { |item| write_sorted(item, json) } }
        else
          value.to_json(json)
        end
      end

      # Every string that is no key, and every number, without building the document.
      private def self.json_values(body : Bytes, found : Set(Bytes)) : Nil
        at = 0
        while at < body.size
          byte = body.unsafe_fetch(at)
          from = at
          if byte == 0x22_u8 # "
            at = string_end(body, at)
            Authorize.values(body[from + 1, {at - from - 2, 0}.max], found) unless key?(body, at)
          elsif byte.unsafe_chr.ascii_number?
            while at < body.size && number?(body.unsafe_fetch(at))
              at += 1
            end
            found << body[from, at - from]
          else
            at += 1
          end
        end
      end

      # Past the closing quote of the string that opens at `at`.
      private def self.string_end(body : Bytes, at : Int32) : Int32
        at += 1
        while at < body.size && (byte = body.unsafe_fetch(at)) != 0x22_u8
          at += byte == 0x5c_u8 ? 2 : 1 # \
        end
        {at + 1, body.size}.min
      end

      private def self.key?(body : Bytes, at : Int32) : Bool
        while at < body.size && AsciiBytes.whitespace?(body.unsafe_fetch(at))
          at += 1
        end
        body[at]? == 0x3a_u8 # :
      end

      private def self.number?(byte : UInt8) : Bool
        char = byte.unsafe_chr
        char.ascii_number? || char.in?('.', '-', '+', 'e', 'E')
      end
    end

    # How much of the baseline's content another answer holds, counted in distinct values.
    # `numbers` are the ones with a digit in them (an id, a price, a date): the words of a page are
    # its site's as often as its own, and these are not.
    record Overlap, shared : Int32, total : Int32, numbers : Int32, numbers_total : Int32 do
      # Fewer numbers than this say nothing, and the words have to.
      NUMBERS_MIN = 4

      def self.of(base : Set(Bytes), other : Set(Bytes)) : Overlap
        shared = numbers = numbers_total = 0
        base.each do |value|
          held = other.includes?(value)
          shared += 1 if held
          next unless telling_number?(value)
          numbers_total += 1
          numbers += 1 if held
        end
        new(shared, base.size, numbers, numbers_total)
      end

      # Three characters or more with a digit among them, and no year: a footer has one.
      private def self.telling_number?(value : Bytes) : Bool
        return false if value.size < 3 || value.none?(&.unsafe_chr.ascii_number?)
        !(value.size == 4 && (value[0, 2] == "19".to_slice || value[0, 2] == "20".to_slice))
      end

      def percent : Int32
        total.zero? ? 0 : shared * 100 // total
      end

      # Next to none of what the baseline got: what is left is the frame both pages share. The words
      # have to be gone as well, or an article whose comments are hidden would do. A frame has some.
      def little? : Bool
        return numbers.zero? && !half_the_words? if numbers_total < NUMBERS_MIN
        numbers * 10 <= numbers_total && (!half_the_words? || (shared <= FRAME_WORDS && shared * 4 <= total * 3))
      end

      # `little?` for two JSON documents, which have no frame to share.
      def next_to_none? : Bool
        shared * 5 <= total && (numbers_total < NUMBERS_MIN ? numbers.zero? : numbers * 10 <= numbers_total)
      end

      def half_the_words? : Bool
        shared * 2 > total
      end

      # The same for a page without its links: a title and a footer are less than this of one.
      def third_of_the_words? : Bool
        shared * 3 > total
      end

      # For what a page does not show: a script of the frame has a number or two of its own.
      def some_numbers? : Bool
        numbers >= NUMBERS_MIN && numbers * 4 > numbers_total
      end

      FRAME_WORDS = 100

      # A good part of the baseline's rows.
      def half? : Bool
        numbers >= HALF_MIN && numbers * 2 >= numbers_total && shared * 2 >= total
      end

      # More numbers than the footer of a site has.
      HALF_MIN = 8

      # The baseline's page, give or take who is greeted in it. Only the numbers can say so.
      def nearly_all? : Bool
        numbers_total >= NUMBERS_MIN && numbers * 10 >= numbers_total * 9 && shared * 10 >= total * 9
      end
    end
  end
end
