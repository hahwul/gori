require "./rule"
require "./ops_endpoint"
require "../../media_type"

module Gori
  module Probe
    module Passive
      # Server-side source delivered instead of executed (category "infoleak"): a `.php` the
      # handler never ran, a `.php.bak` or `.inc` served as a file, a JSP or ASP.NET page read
      # back raw. The body shows the code itself (queries, include paths, often credentials),
      # and the same misconfiguration usually serves every other file of that kind.
      #
      # Fires on a 2xx response typed as a page or a plain file (HTML, XHTML, `text/plain`,
      # `application/octet-stream`, a PHP type, or no type) when:
      #   * the body opens, after an optional BOM and whitespace, with `<?php` and whitespace;
      #   * or it opens with a page directive, `<%@` and a directive name, closed by `%>` within
      #     1 KiB, optionally after `<%-- … --%>` comments. JSP's lowercase `page`, `taglib`,
      #     `include`; ASP.NET's `Page`, `Control`, `Master`, `WebHandler`, …; classic ASP's
      #     `LANGUAGE`/`CODEPAGE`. A lowercase `page` with ASP.NET attributes is ASP.NET;
      #   * or, at Low, an HTML page carries a raw `<?php` and whitespace in its markup. A browser
      #     reads that as a bogus comment and shows nothing, so no page that teaches PHP can
      #     display it that way; it is a template the server did not run.
      #
      # Refuses: JSON, JavaScript, CSS, XML and every other type (code inside a string or a
      # bundle), a download (`Content-Disposition: attachment`) or a sandbox-CSP raw view, an
      # `<?xml` declaration or other processing instruction, the short tags `<?=` and `<? ` and a
      # bare `<%` (EJS and underscore templates use them), and inside an HTML page a `<?php` in
      # script, style, textarea, title, xmp, iframe, noembed, noframes, noscript, plaintext, a
      # comment, CDATA or an attribute value, where a page can hold it as text. Escaped source
      # (`&lt;?php`) is text, not code.
      #
      # Known misses: short open tags, a PHP file that opens with HTML or a shebang before its
      # first `<?php`, JSP or ASP files with no directive, ColdFusion and the other server
      # template languages, and source served under a type outside the list above.
      # Known FPs: a code host's or paste site's raw view that sends neither an attachment
      # header nor a sandbox CSP, and a CMS that stores a raw `<?php` in page markup. A served
      # `wp-config.php` also fires `exposed_config` for its credentials; the two findings are
      # kept apart because each has its own fix.
      #
      # Evidence names the language and where it was found, never the code.
      class SourceCodeDisclosed < Rule
        def info : RuleInfo
          RuleInfo.new("source_code_disclosed", "Server-side source code disclosed",
            "Detects PHP, JSP and ASP.NET source served instead of executed: a body that opens " \
            "with the language's open tag or page directive, or a raw PHP tag in an HTML page.",
            Category::INFOLEAK)
        end

        PAGE_TYPES = {"text/html", "application/xhtml+xml", "text/plain", "application/octet-stream",
                      "application/x-httpd-php", "application/x-php", "text/x-php"}

        JSP_DIRECTIVES    = {"page", "taglib", "include", "tag", "attribute", "variable"}
        ASPNET_DIRECTIVES = {"page", "control", "master", "import", "register", "assembly", "webhandler",
                             "webservice", "application", "outputcache", "implements", "reference",
                             "previouspagetype", "mastertype", "servicehost"}
        CLASSIC_DIRECTIVES = {"language", "codepage", "enablesessionstate", "lcid", "transaction"}
        ASPNET_ATTRIBUTES  = {"language=\"c#\"", "language=c#", "language=\"vb\"", "language=vb",
                              "codebehind=", "codefile=", "inherits=", "autoeventwireup=", "masterpagefile="}

        # Elements whose content a browser shows or runs as text, so a page can hold `<?php`
        # there without it being markup. `plaintext` never closes.
        RAW_ELEMENTS = {"script", "style", "textarea", "title", "xmp", "iframe", "noembed",
                        "noframes", "noscript"}

        # The prefilter: a page without a raw tag anywhere never reaches the walk.
        class_getter inline_php_tag : Regex { Utf8.tolerant(/<\?php\s/i) }

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless (resp = ctx.response) && (200..299).includes?(resp.status)
          return unless text = ctx.body_text
          b = text.to_slice
          i = OpsEndpoint.lead(b)
          opens_tag = i + 1 < b.size && b[i] == '<'.ord && (b[i + 1] == '?'.ord || b[i + 1] == '%'.ord)
          return unless opens_tag || ctx.html?
          essence = MediaType.essence(ctx.content_type)
          return unless essence.nil? || PAGE_TYPES.includes?(essence)
          return if OpsEndpoint.user_file?(resp.headers)

          if opens_tag && (lang = SourceCodeDisclosed.leading_language(b, i))
            acc << det(ctx, "#{lang} source at body start", Store::Severity::Medium)
          elsif ctx.html? && SourceCodeDisclosed.inline_php_tag.matches?(text) && SourceCodeDisclosed.inline_php?(b)
            acc << det(ctx, "PHP open tag in HTML", Store::Severity::Low)
          end
        end

        # The language whose open tag or page directive starts at `i`, or nil.
        def self.leading_language(b : Bytes, i : Int32) : String?
          return "PHP" if php_tag?(b, i)
          while starts_at?(b, i, "<%--".to_slice)
            close = index_of(b, "--%>".to_slice, i + 4) || return
            i = OpsEndpoint.lead(b[close + 4..]) + close + 4
          end
          return unless starts_at?(b, i, "<%@".to_slice)
          directive_language(b, i + 3)
        end

        # A raw `<?php` in the markup of an HTML document, outside every place a page can carry it
        # as text. One forward pass: each skip resumes past what it skipped.
        def self.inline_php?(b : Bytes) : Bool
          i = 0
          while lt = b.index('<'.ord.to_u8, i)
            i = lt + 1
            break unless nxt = b[i]?
            if nxt == '?'.ord
              return true if php_tag?(b, lt)
            elsif starts_at?(b, lt, "<!--".to_slice)
              i = (index_of(b, "-->".to_slice, lt + 4) || return false) + 3
            elsif ci_at?(b, lt, "<![cdata[")
              i = (index_of(b, "]]>".to_slice, lt + 9) || return false) + 3
            elsif nxt.unsafe_chr.ascii_letter?
              j = i
              while j < b.size && b[j].unsafe_chr.ascii_alphanumeric?
                j += 1
              end
              name = String.new(b[i, j - i]).downcase
              return false if name == "plaintext"
              i = tag_end(b, j) || return false
              if RAW_ELEMENTS.includes?(name)
                i = close_tag(b, name, i) || return false
              end
            end
          end
          false
        end

        private def self.php_tag?(b : Bytes, i : Int32) : Bool
          ci_at?(b, i, "<?php") && (c = b[i + 5]?) && c.unsafe_chr.ascii_whitespace? || false
        end

        private def self.directive_language(b : Bytes, i : Int32) : String?
          while i < b.size && b[i].unsafe_chr.ascii_whitespace?
            i += 1
          end
          j = i
          while j < b.size && b[j].unsafe_chr.ascii_letter?
            j += 1
          end
          return if j == i || j >= b.size
          return unless b[j].unsafe_chr.ascii_whitespace? || b[j] == '='.ord || b[j] == '%'.ord
          close = index_of(b, "%>".to_slice, j)
          return unless close && close - j <= 1024
          name = String.new(b[i, j - i])
          down = name.downcase
          return "classic ASP" if CLASSIC_DIRECTIVES.includes?(down)
          if name == "page"
            attrs = String.new(b[j, close - j]).downcase.delete(' ')
            return ASPNET_ATTRIBUTES.any? { |a| attrs.includes?(a) } ? "ASP.NET" : "JSP"
          end
          return "JSP" if JSP_DIRECTIVES.includes?(name)
          "ASP.NET" if ASPNET_DIRECTIVES.includes?(down)
        end

        # Past the `>` closing a start tag whose name ends at `j`. A quote opens a value only
        # after `=`, as in the HTML tokenizer. nil when the tag never closes.
        private def self.tag_end(b : Bytes, j : Int32) : Int32?
          quote = 0_u8
          after_eq = false
          while j < b.size
            c = b[j]
            if quote != 0
              quote = 0_u8 if c == quote
            elsif c == '>'.ord
              return j + 1
            elsif after_eq && (c == '"'.ord || c == '\''.ord)
              quote = c
            end
            after_eq = quote == 0 && (c == '='.ord || (after_eq && c.unsafe_chr.ascii_whitespace?))
            j += 1
          end
          nil
        end

        # Past the end tag `</name>` that closes a raw element, or nil when there is none.
        private def self.close_tag(b : Bytes, name : String, i : Int32) : Int32?
          while lt = index_of(b, "</".to_slice, i)
            k = lt + 2 + name.bytesize
            if ci_at?(b, lt + 2, name) && (k >= b.size || b[k].unsafe_chr.ascii_whitespace? || b[k] == '>'.ord || b[k] == '/'.ord)
              return tag_end(b, k)
            end
            i = lt + 2
          end
          nil
        end

        # `b` at `i` equals the lowercase ASCII `needle`, ignoring case.
        private def self.ci_at?(b : Bytes, i : Int32, needle : String) : Bool
          n = needle.to_slice
          return false if i + n.size > b.size
          n.size.times { |k| return false unless b[i + k].unsafe_chr.downcase.ord == n[k] }
          true
        end

        private def self.starts_at?(b : Bytes, i : Int32, needle : Bytes) : Bool
          i + needle.size <= b.size && b[i, needle.size] == needle
        end

        private def self.index_of(b : Bytes, needle : Bytes, from : Int32) : Int32?
          while from < b.size && (at = b.index(needle[0], from))
            return at if starts_at?(b, at, needle)
            from = at + 1
          end
          nil
        end

        private def det(ctx : Context, evidence : String, severity : Store::Severity) : Detection
          Detection.new("source_code_disclosed", Category::INFOLEAK, ctx.host, ctx.url,
            "Server-side source code disclosed", severity, evidence, ctx.fid)
        end
      end
    end
  end
end
