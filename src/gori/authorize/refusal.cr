require "json"
require "../sign_in"

module Gori
  module Authorize
    # What a 2xx body says about itself: that it is a refusal, a sign-in form, or an app shell with
    # nothing of its own in it. Each test errs towards "no": a missed one leaves a verdict as the
    # status and the bytes alone would have it.
    module Refusal
      # A refusal is a short envelope. Past this a body is read as content.
      ENVELOPE_MAX = 4096

      CODE_KEYS = {"code", "status", "statusCode", "status_code", "errorCode", "error_code", "error", "extensions", "meta"}
      # A record can hold a `code` or a `status` of its own (a room 403, a payment that is
      # `unauthorized`), so a code counts only beside one of these.
      SPEAKING_KEYS = {"message", "msg", "error", "errors", "detail", "reason", "error_description", "success", "ok"}
      DATA_KEYS     = {"data", "result", "results", "items", "payload", "content"}
      WORDS         = Set{"UNAUTHENTICATED", "UNAUTHORIZED", "UNAUTHORISED", "FORBIDDEN", "ACCESS_DENIED",
                          "PERMISSION_DENIED", "NOT_AUTHENTICATED", "NOT_AUTHORIZED", "AUTHENTICATION_REQUIRED",
                          "LOGIN_REQUIRED", "INVALID_TOKEN", "TOKEN_EXPIRED"}

      # The code a JSON body refuses with (`{"code":401,"msg":"…"}`, a GraphQL `UNAUTHENTICATED`
      # with no data), or nil.
      def self.stated_code(body : Bytes) : String?
        return nil if body.size > ENVELOPE_MAX
        return nil unless body.find { |b| !b.unsafe_chr.ascii_whitespace? } == 0x7b_u8 # {
        doc = JSON.parse(String.new(body)).as_h?
        return nil unless doc && SPEAKING_KEYS.any? { |k| doc.has_key?(k) }
        return nil if {"success", "ok"}.any? { |k| doc[k]?.try(&.raw) == true }
        return nil if DATA_KEYS.any? { |k| doc[k]?.try { |v| !blank?(v) } }
        code_in(doc) || doc["errors"]?.try(&.as_a?).try(&.first?).try(&.as_h?).try { |e| code_in(e) }
      rescue JSON::ParseException
        nil
      end

      private def self.code_in(doc : Hash(String, JSON::Any), deep : Bool = true) : String?
        CODE_KEYS.each do |key|
          value = doc[key]? || next
          if nested = value.as_h?
            found = deep ? code_in(nested, false) : nil
            return found if found
          elsif found = refusing(key, value)
            return found
          end
        end
        nil
      end

      private def self.refusing(key : String, value : JSON::Any) : String?
        text = value.as_i64?.try(&.to_s) || value.as_s? || return nil
        return text if text == "401" || text == "403"
        return nil if key == "status" # a record's own state as often as a refusal
        word = text.upcase.tr("- ", "__")
        word if WORDS.includes?(word)
      end

      # Nothing in it: null, empty, or an object whose every value is (`{"me":null}`).
      private def self.blank?(value : JSON::Any) : Bool
        case raw = value.raw
        when Nil, false then true
        when String     then raw.empty?
        when Array      then raw.empty?
        when Hash       then raw.each_value.all? { |v| blank?(v) }
        else                 false
        end
      end

      # Only the first of a page is searched: a sign-in form is near the top of a short one.
      FORM_WINDOW = 256 * 1024

      # Does this page ask for one password? A sign-up or change-password form asks for more.
      def self.sign_in_form?(body : Bytes?) : Bool
        return false if body.nil? || !markup?(body)
        text = String.new(body[0, {body.size, FORM_WINDOW}.min]).scrub
        first = SignIn.password_field.match(text) || return false
        SignIn.password_field.match(text, first.end).nil?
      end

      SHELL_MAX        = 64 * 1024
      SHELL_TEXT_MAX   =   40 # "Loading…"
      SHELL_INLINE_MAX = 4096
      SHELL_TAG_MAX    = 1024
      # Elements whose content is not text the page shows.
      UNSEEN = {"script", "style", "noscript", "title", "template"}

      # Tags that show or hold something without any text: a form filled in, a picture, a link.
      CONTENT_TAG = /\A<(?:a|area|audio|button|embed|iframe|img|input|object|option|select|textarea|video)\b/
      # A value of some length handed to the script by an attribute.
      DATA_ATTRIBUTE = /\sdata-[^\s=>]+\s*=\s*["']?[^"'\s>]{8}/

      # Is this page only a frame a script fills in: no text of its own, no data inlined, and an
      # external script? A single-page app answers every route with it, whoever asks, so two equal
      # copies say nothing about the data behind the route.
      def self.app_shell?(body : Bytes?) : Bool
        return false if body.nil? || body.size > SHELL_MAX || !markup?(body)
        ShellScan.new(lowered(body)).shell?
      end

      # A scanner rather than patterns, so an unclosed tag costs one pass and not one per tag.
      private class ShellScan
        def initialize(@page : String)
          @at = @text = @inline = 0
          @loads = false
        end

        def shell? : Bool
          while open = text_until_tag
            return false if @text > SHELL_TEXT_MAX || !pass(open)
          end
          @loads && @text <= SHELL_TEXT_MAX
        end

        # Counts the text up to the next `<` and answers where that is.
        private def text_until_tag : Int32?
          open = @page.byte_index('<'.ord, @at)
          @text += @page.to_slice[@at...(open || @page.bytesize)].count { |b| !b.unsafe_chr.ascii_whitespace? }
          open
        end

        # Moves past the comment, or the tag and any content the page does not show. False for one
        # that never closes and for one that carries data.
        private def pass(open : Int32) : Bool
          if @page.byte_slice(open, 4) == "<!--"
            @at = (@page.byte_index("-->", open) || return false) + 3
            return true
          end
          close = @page.byte_index('>'.ord, open) || return false
          tag = @page.byte_slice(open, close - open)
          return false if tag.bytesize > SHELL_TAG_MAX || data?(tag)
          @at = close + 1
          name = UNSEEN.find { |n| tag.byte_slice(1, n.bytesize) == n }
          return !carries_content?(tag) unless name
          stop = @page.byte_index("</#{name}", @at) || return false
          return false if name == "script" && !script(tag, @page.byte_slice(@at, stop - @at))
          @at = stop
          true
        end

        private def script(tag : String, code : String) : Bool
          @loads ||= tag.includes?("src=")
          @inline += code.bytesize
          @inline <= SHELL_INLINE_MAX && !data?(code)
        end

        private def carries_content?(tag : String) : Bool
          text = tag.scrub
          text.matches?(CONTENT_TAG) || text.matches?(DATA_ATTRIBUTE)
        end

        # Inlined JSON, as is (`{"user":…}`) or escaped into an attribute.
        private def data?(text : String) : Bool
          text.includes?("\":") || text.includes?("&quot;") || text.includes?("&#34;")
        end
      end

      # ASCII letters lowered and nothing else, so tag names compare and offsets hold.
      private def self.lowered(body : Bytes) : String
        String.new(body.map { |b| b.unsafe_chr.ascii_uppercase? ? b | 0x20_u8 : b })
      end

      private def self.markup?(body : Bytes) : Bool
        body.find { |b| !b.unsafe_chr.ascii_whitespace? && b < 0x80_u8 } == 0x3c_u8 # <, past a BOM
      end
    end
  end
end
