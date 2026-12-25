require "../ascii_bytes"

module Gori
  module Authorize
    # An HTML page cut into what it shows and what it runs, as slices of the body. A scanner rather
    # than patterns, so an unclosed tag costs one pass and not one per tag.
    module Markup
      enum Part
        Tag # `<…`, up to its `>`
        Text
        Title
        Script
        Unseen # a style, a noscript or a template
      end

      # The elements whose content is not text in the page: `<name`, `</name`, what it is.
      RAW = [{"<script".to_slice, "</script".to_slice, Part::Script},
             {"<title".to_slice, "</title".to_slice, Part::Title},
             {"<style".to_slice, "</style".to_slice, Part::Unseen},
             {"<noscript".to_slice, "</noscript".to_slice, Part::Unseen},
             {"<template".to_slice, "</template".to_slice, Part::Unseen}]

      COMMENT     = "<!--".to_slice
      COMMENT_END = "-->".to_slice

      # Does the body start with a tag, give or take a BOM?
      def self.page?(body : Bytes) : Bool
        body.find { |b| !AsciiBytes.whitespace?(b) && b < 0x80_u8 } == 0x3c_u8 # <
      end

      # Ends at the first comment, tag or element that never closes.
      def self.each(body : Bytes, & : Part, Bytes ->) : Nil
        at = 0
        raw = nil.as({Bytes, Bytes, Part}?)
        while at < body.size
          from = at
          if raw
            at = AsciiBytes.index_ci(body, raw[1], from) || return
            part, raw = raw[2], nil
          elsif body.unsafe_fetch(at) != 0x3c_u8 # <
            at = body.index(0x3c_u8, from) || body.size
            part = Part::Text
          elsif AsciiBytes.starts_with_ci?(body[at..], COMMENT)
            at = (AsciiBytes.index(body, COMMENT_END, from) || return) + COMMENT_END.size
            next
          else
            stop = body.index(0x3e_u8, from) || return # >
            at = stop + 1
            part = Part::Tag
            raw = raw_element(body[from, stop - from])
          end
          yield part, body[from, (part.tag? ? at - 1 : at) - from]
        end
      end

      private def self.raw_element(tag : Bytes) : {Bytes, Bytes, Part}?
        # `<title/>` in XML. A script that closes itself does not, in HTML.
        found = RAW.find { |(name, _, _)| named?(tag, name) }
        found unless found && !found[2].script? && tag.last == 0x2f_u8 # /
      end

      # Is `tag` a `name` (`<img`, lowercase)?
      def self.named?(tag : Bytes, name : Bytes) : Bool
        AsciiBytes.starts_with_ci?(tag, name) && !tag[name.size]?.try(&.unsafe_chr.ascii_alphanumeric?)
      end
    end
  end
end
