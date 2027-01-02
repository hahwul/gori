require "./markup_context"
require "../../ascii_bytes"
require "../../utf8"

module Gori
  module Probe
    module Active
      # Whether a value that a page prints stands where a framework in the browser reads `{{…}}`. AngularJS and
      # Vue (with its compiler) take the page itself for their template, so a `{{…}}` that the server put there
      # out of a parameter is code. Escaping changes no brace, and a browser has decoded `&#123;` before the
      # framework looks.
      #
      # The elements around the value tell: one of them starts the application or has a directive, and none
      # switches it off (`ng-non-bindable`, `v-pre`). A page that a server or a build rendered (Angular 2 and
      # later, Nuxt) has neither. AngularJS reads attributes as well as text, Vue text alone.
      #
      # Known misses: an application that only a bundle starts, on a page without a directive around the value;
      # text of a `<textarea>`, a `<title>` or a template in a `<script>`.
      module ClientTemplate
        # Places read of one value.
        MAX_PLACES = 16

        # A page without any of these has no such framework.
        HINT = Utf8.tolerant(/\bng[-:_][a-z]|angular|\sv-[a-z]|\bVue\b|createApp|\s[:@][a-z][\w.:-]{0,64}=["']/)

        # The attributes of a tag. Not `ng-version` or `ng-reflect-…`, which Angular 2 and later leave.
        ANGULAR     = Utf8.tolerant(/\s(?:data-|x-)?ng[-:_](?:app|controller|strict-di|cloak|init|repeat|if|show|hide|class|view|include|switch|form|model|bind|click|submit|style|href|src|disabled)\b/i)
        VUE         = Utf8.tolerant(/\sv-(?:cloak|if|else|for|model|on|bind|show|html|text|scope|slot|once)\b/i)
        ANGULAR_OFF = Utf8.tolerant(/\s(?:data-|x-)?ng-non-bindable\b/i)
        # `:items="…"` and `@select="…"`, which Alpine has as well, with an `x-data` or from Livewire.
        VUE_SHORT = Utf8.tolerant(/\s[:@][a-z][\w.:-]{0,64}=/)
        ALPINE    = Utf8.tolerant(/\s(?:x-data|wire:[a-z])|\balpine(?:js|[@.-]\d|\.(?:min\.)?js|\.(?:start|data|store)\b)|\blivewire(?:\.(?:min\.)?js|\.(?:start|on)\b|[@\/-]\d)/i)
        # What a server rendered has its template in the bundle.
        VUE_OFF = Utf8.tolerant(/\s(?:v-pre|data-server-rendered)\b/i)

        # The one directive that pages have as a class.
        ANGULAR_CLASS = Utf8.tolerant(/\sclass\s*=\s*(?:"[^"]*(?<![\w-])ng-(?:cloak|app)(?![\w-])|'[^']*(?<![\w-])ng-(?:cloak|app)(?![\w-]))/i)

        # A directive anywhere in a page, where prose may name one and a class be called `v-text-field`.
        VUE_IN_PAGE = Utf8.tolerant(/\sv-(?:(?:if|else-if|for|model|on|bind|show|html|text|slot)(?:[:.][\w.:\[\]-]{1,64})?(?:\s?=\s?["']|=[^\s>=])|(?:cloak|else|once)(?:\s?[>=\/]|\s[\w:@.-]{1,64}=))/i)

        VUE_SHORT_IN_PAGE = Utf8.tolerant(/<[a-z](?:[^<>"'\s]++|\s(?![:@][a-z])|"[^"]*+"|'[^']*+'){0,400}+\s[:@][a-z][\w.:-]{0,64}=["']/i)

        # Another pair of delimiters, as an application has whose server uses `{{` itself.
        OTHER_DELIMITERS = Utf8.tolerant(/\b(?:delimiters\s*[:=]\s*\[|startSymbol\s*\()\s*(["'])(?!\{\{\1)[^\w\s"']{2,4}\1/)
        # A name in one, for a page whose script sets them.
        OTHER_MARKS = Utf8.tolerant(/\[\[\s?(?!(?:null|true|false)\b)[a-z_$][\w$.]{0,64}\s?(?:\|[^\[\]]{1,64})?\]\]|\{\[\{|\[\{\[/)

        # What starts one from the page: over the whole of it, or on the element with an id. Other widgets have
        # an `el` too.
        ANGULAR_ON_ALL = Utf8.tolerant(/\bangular\s*\.\s*bootstrap\s*\(\s*document\s*[,.](?!\s*(?:get|query))/)
        VUE_ON_ID      = Utf8.tolerant(/(?:\bel\s*:\s*|\.\$?mount\s*\(\s*)(["'])#([\w-]{1,64})\1/)
        VUE_ITSELF     = Utf8.tolerant(/\bVue\b|\bcreateApp\b|\bvue[\w.@\/-]{0,64}\.js\b/)

        # The framework that evaluates `{{expression}}` behind each of `canaries` in `page`, nil for none.
        def self.frameworks(page : String, canaries : Array(String), expression : String) : Array(String?)
          found = Array(String?).new(canaries.size, nil)
          return found unless HINT.matches?(page) && !OTHER_DELIMITERS.matches?(page)
          at = canaries.each_with_index.flat_map { |(canary, i)| places(page, canary, expression).map { |offset| {offset, i} } }.to_a.sort!
          return found if at.empty? || (OTHER_MARKS.matches?(page) && !braces?(page, expression) && OTHER_MARKS.matches?(without_scripts(page)))
          reader = Reader.new(page)
          MarkupContext.within(page, at.map(&.[0])).each_with_index do |(place, around), k|
            found[at[k][1]] ||= reader.framework(place, around)
          end
          found
        end

        # What one page says about its frameworks.
        private class Reader
          # What a start tag says.
          record Tag, angular : Bool, angular_off : Bool, vue : Bool, vue_off : Bool, id : String?

          @tags = {} of String => Tag

          def initialize(@page : String)
          end

          def framework(place : MarkupContext::Place, around : Array(String)) : String?
            return nil unless place.kind.text? || place.kind.attribute? || place.kind.link? || place.ng
            tags = around.map { |tag| @tags[tag] ||= read(tag) }
            return "AngularJS" if tags.none?(&.angular_off) && (tags.any?(&.angular) || angular_on_all?)
            "Vue" if place.kind.text? && tags.none?(&.vue_off) && tags.any? { |tag| tag.vue || tag.id.try { |id| vue_ids.includes?(id) } }
          end

          private getter? angular_on_all : Bool { ANGULAR_ON_ALL.matches?(@page) }

          private getter? alpine : Bool { ALPINE.matches?(@page) }

          private getter vue_ids : Set(String) do
            directive = VUE_IN_PAGE.matches?(@page) || (!alpine? && VUE_SHORT_IN_PAGE.matches?(ClientTemplate.without_scripts(@page)))
            ids = directive || VUE_ITSELF.matches?(@page) ? @page.scan(VUE_ON_ID).map(&.[2]).to_set : Set(String).new
            ids << "app" if directive # what every guide mounts it on, from a bundle too
            ids
          end

          # A value may look like an attribute: `class="v-text-field"`.
          private def read(tag : String) : Tag
            names = tag.gsub(QUOTED, "= ")
            Tag.new(ANGULAR.matches?(names) || ANGULAR_CLASS.matches?(tag), ANGULAR_OFF.matches?(names), VUE.matches?(names) || (!alpine? && VUE_SHORT.matches?(names)), VUE_OFF.matches?(names), ID.match(tag).try(&.[1]))
          end

          private QUOTED = Utf8.tolerant(/=\s*(?:"[^"]*"?|'[^']*'?)/)
          private ID     = Utf8.tolerant(/\sid\s*=\s*["']?([\w-]+)/i)
        end

        # The page without what its scripts hold, where `[[a]]` is a list.
        protected def self.without_scripts(page : String) : String
          pieces = page.split(SCRIPT)
          String.build do |io|
            pieces.each_with_index { |piece, i| io << (i == 0 ? piece : piece.partition(SCRIPT_END)[2]) }
          end
        end

        private SCRIPT     = Utf8.tolerant(/<script\b/i)
        private SCRIPT_END = Utf8.tolerant(/<\/script/i)

        # Whether the page has a `{{` of its own.
        private def self.braces?(page : String, expression : String) : Bool
          bytes, at = page.to_slice, 0
          while at = AsciiBytes.index(bytes, "{{".to_slice, at)
            at += 2
            return true unless bytes[at, {expression.bytesize, bytes.size - at}.min] == expression.to_slice
          end
          false
        end

        # Where `canary` comes back with the expression right behind it.
        private def self.places(page : String, canary : String, expression : String) : Array(Int32)
          bytes, from, found = page.to_slice, 0, [] of Int32
          while found.size < MAX_PLACES && (at = AsciiBytes.index(bytes, canary.to_slice, from))
            from = at + canary.bytesize
            behind = Utf8.text(bytes[from, {REACH, bytes.size - from}.min])
            found << at if BRACES.match(behind).try(&.post_match.starts_with?(expression))
          end
          found
        end

        private BRACES = /\A(?:\{|&#0?123;|&#x7b;|&lcub;|&lbrace;){2}/i
        private REACH  = 40
      end
    end
  end
end
