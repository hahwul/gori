require "uri"
require "../ascii_bytes"
require "../media_type"
require "./types"

module Gori::Fuzz
  # Whether a response hands a payload's own markup back unescaped: a payload with a `<` or a
  # `"`, byte for byte, in a response a browser parses as markup.
  #
  # Auto-calibration asks this of a row it is about to drop. It masks the echo so a payload's
  # own words are not an anomaly, which made a page that reflects `<script>alert(1)</script>`
  # raw the same as one that reflects a nonce.
  module RawEcho
    # A bare `"`, `<` or `">` is in every page.
    MIN_BYTES = 3

    # `samples` are the row's calibration set. A payload one of their pages already holds
    # (`<b>`) is the page's own text, so finding it in the row says nothing.
    def self.in?(job : Job, head : Bytes, body : Bytes, samples : Array(BaselineSample)) : Bool
      spellings = spellings(job)
      return false if spellings.empty? || !markup?(head, body)
      spellings.any? do |s|
        echoed?(body, s) && samples.none? { |b| b.body.try { |page| echoed?(page, s) } }
      end
    end

    # Whether a browser would parse the response as markup. With no declared type that is up to
    # its sniffing, which never reads a JSON document as a page.
    def self.markup?(head : Bytes, body : Bytes) : Bool
      type = MediaType.of(head)
      return MediaType.markup?(type) if MediaType.essence(type)
      !{'{'.ord, '['.ord}.includes?(body.find { |b| !b.unsafe_chr.ascii_whitespace? })
    end

    # What to look for: the payloads this row varied, each as generated and, for a list that is
    # already percent-encoded, as the server decodes it.
    private def self.spellings(job : Job) : Array(Bytes)
      list = [] of Bytes
      pos = job.position
      payloads = pos ? job.payloads[pos, 1]? || job.payloads : job.payloads
      payloads.each do |payload|
        add(list, payload.to_slice)
        add(list, URI.decode_www_form(payload).to_slice) if payload.includes?('%')
      end
      list
    end

    private def self.add(list : Array(Bytes), bytes : Bytes) : Nil
      return if bytes.size < MIN_BYTES || list.includes?(bytes)
      list << bytes if bytes.includes?(LT) || bytes.includes?(QUOTE)
    end

    private LT        = '<'.ord.to_u8
    private QUOTE     = '"'.ord.to_u8
    private BACKSLASH = '\\'.ord.to_u8

    # `";alert(1)//` is also inside its own JavaScript-escaped form, `\";alert(1)//`. So a payload
    # that starts with its quote and has no `<` counts only where no backslash escapes it.
    private def self.echoed?(page : Bytes, payload : Bytes) : Bool
      escapable = payload[0] == QUOTE && !payload.includes?(LT)
      at = 0
      while found = AsciiBytes.index(page, payload, at)
        return true unless escapable && escaped?(page, found)
        at = found + 1
      end
      false
    end

    private def self.escaped?(page : Bytes, at : Int32) : Bool
      slashes = 0
      while at > slashes && page[at - slashes - 1] == BACKSLASH
        slashes += 1
      end
      slashes.odd?
    end
  end
end
