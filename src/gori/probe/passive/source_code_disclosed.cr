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
      #   * or, at Low, an HTML page that opens with markup carries a raw `<?php` and whitespace
      #     in its markup. A browser
      #     reads that as a bogus comment and shows nothing, so no page that teaches PHP can
      #     display it that way; it is a template the server did not run.
      #
      # Refuses: JSON, JavaScript, CSS, XML and every other type (code inside a string or a
      # bundle), JSON or JSONP served under PHP's default `text/html` (the body does not open
      # with markup), any `Content-Disposition` (a raw view or a download names its file; a script
      # the server failed to run carries none) or a sandbox-CSP raw view, an
      # `<?xml` declaration or other processing instruction, the short tags `<?=` and `<? ` and a
      # bare `<%` (EJS and underscore templates use them), and inside an HTML page a `<?php` in
      # script, style, textarea, title, xmp, iframe, noembed, noframes, noscript, plaintext, a
      # comment, a bogus comment (`<!…>`), CDATA, an end tag's attributes or an attribute value
      # (a quote inside an unquoted value is data, as in the tokenizer), where a page can hold
      # it as text. A script that holds `<!--` is left to the tokenizer's escaped states, which
      # the walk does not model, so the rest of the page is refused. Escaped source (`&lt;?php`)
      # is text, not code. A response to a request that itself carried `<?php` or `<%@`, raw or
      # percent-encoded, anywhere in its head (target, User-Agent, Referer, cookies) or body is
      # refused too: an upload preview or a reflection echoes the operator's own payload, which
      # says nothing about the server.
      #
      # Known misses: short open tags, a PHP file that opens with HTML or a shebang before its
      # first `<?php`, JSP or ASP files with no directive, ColdFusion and the other server
      # template languages, source served under a type outside the list above, and anything
      # past the first 64 KiB of the decoded body (`Context::BODY_CAP`), which is all it reads.
      # Known FP: a CMS that stores a raw `<?php` in page markup. A public code host or paste
      # site is left alone by host, including a raw view that sends neither an attachment
      # header nor a sandbox CSP. A served `wp-config.php` also fires `exposed_config` for its
      # credentials; the two findings are kept apart because each has its own fix.
      #
      # Evidence names the language and where it was found, never the code.
      class SourceCodeDisclosed < Rule
        def info : RuleInfo
          RuleInfo.new("source_code_disclosed", "Server-side source code disclosed",
            "Detects PHP, JSP and ASP.NET source served instead of executed: a body that opens " \
            "with the language's open tag or page directive, or a raw PHP tag in an HTML page.",
            Category::INFOLEAK)
        end

        # `application/x-trash` is what Debian's mime.types gives `.bak`, `.old` and `~` files.
        PAGE_TYPES = {"text/html", "application/xhtml+xml", "text/plain", "application/octet-stream",
                      "application/x-httpd-php", "application/x-httpd-php-source", "application/x-php",
                      "text/x-php", "application/x-trash", "binary/octet-stream"}

        # What a request carrying source would hold, lowercased: raw and percent-encoded.
        REQUEST_OPENERS = {"<?php", "%3c%3fphp", "<%@", "%3c%25@", "%3c%25%40"}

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
          return unless found = SourceCodeDisclosed.find(text, ctx.html?)
          essence = MediaType.essence(ctx.content_type)
          # `application/x-httpd-php74`, `x-httpd-ea-php81`: a server's own name for its handler.
          return unless essence.nil? || PAGE_TYPES.includes?(essence) || essence.starts_with?("application/x-httpd-")
          return if resp.headers.has?("Content-Disposition") || OpsEndpoint.user_file?(resp.headers)
          return if OpsEndpoint.code_host?(ctx.host)
          return if SourceCodeDisclosed.echoed?(ctx)
          acc << Detection.new("source_code_disclosed", Category::INFOLEAK, ctx.host, ctx.url,
            "Server-side source code disclosed", found[1], found[0], ctx.fid)
        end

        # The request carried a source opener, so the response may be echoing it.
        def self.echoed?(ctx : Context) : Bool
          ctx.once! # so may the Referer
          sent = "#{ctx.request_head_text}\n#{ctx.request_body_text}".downcase
          REQUEST_OPENERS.any? { |o| sent.includes?(o) }
        end

        # {evidence, severity} for source in `text`, which must open with markup; the inline scan
        # runs only on an HTML page.
        def self.find(text : String, html : Bool) : {String, Store::Severity}?
          b = text.to_slice
          i = OpsEndpoint.lead(b)
          return unless b[i]? == '<'.ord
          if lang = leading_language(b, i)
            {"#{lang} source at body start", Store::Severity::Medium}
          elsif html && inline_php_tag.matches?(text) && inline_php?(b)
            {"PHP open tag in HTML", Store::Severity::Low}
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
            return true if php_tag?(b, lt)
            i = past_markup(b, lt) || return false
          end
          false
        end

        # Where the scan resumes after the `<` at `lt`: past a comment, a CDATA section, a bogus
        # comment, an end tag or a start tag (and the content of a raw element). nil when the
        # rest of the body is held as text.
        private def self.past_markup(b : Bytes, lt : Int32) : Int32?
          c = b[lt + 1]? || return
          if starts_at?(b, lt, "<!--".to_slice)
            past(b, "-->", lt + 4)
          elsif ci_at?(b, lt, "<![cdata[")
            past(b, "]]>", lt + 9)
          elsif c == '!'.ord || (c == '/'.ord && !b[lt + 2]?.try(&.unsafe_chr.ascii_letter?))
            past(b, ">", lt + 2)
          elsif c == '/'.ord
            tag_end(b, lt + 2)
          elsif c.unsafe_chr.ascii_letter?
            past_element(b, lt + 1)
          else
            lt + 1
          end
        end

        # Past the first `close` at or after `from`, or nil.
        private def self.past(b : Bytes, close : String, from : Int32) : Int32?
          index_of(b, close.to_slice, from).try(&.+(close.bytesize))
        end

        private def self.past_element(b : Bytes, i : Int32) : Int32?
          j = i
          while j < b.size && b[j].unsafe_chr.ascii_alphanumeric?
            j += 1
          end
          name = String.new(b[i, j - i]).downcase
          return if name == "plaintext"
          after = tag_end(b, j) || return
          return after unless RAW_ELEMENTS.includes?(name)
          close = end_tag(b, name, after) || return
          return if name == "script" && index_of(b[0, close], "<!--".to_slice, after)
          tag_end(b, close + 2 + name.bytesize)
        end

        private def self.php_tag?(b : Bytes, i : Int32) : Bool
          ci_at?(b, i, "<?php") && (c = b[i + 5]?) && c.unsafe_chr.ascii_whitespace? || false
        end

        private def self.directive_language(b : Bytes, i : Int32) : String?
          name, attrs = directive(b, i) || return
          down = name.downcase
          return "classic ASP" if CLASSIC_DIRECTIVES.includes?(down)
          return ASPNET_ATTRIBUTES.any? { |a| attrs.includes?(a) } ? "ASP.NET" : "JSP" if name == "page"
          return "JSP" if JSP_DIRECTIVES.includes?(name)
          "ASP.NET" if ASPNET_DIRECTIVES.includes?(down)
        end

        # {name, attributes lowercased without spaces} of the directive after `<%@`, closed by
        # `%>` within 1 KiB; nil otherwise.
        private def self.directive(b : Bytes, i : Int32) : {String, String}?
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
          {String.new(b[i, j - i]), String.new(b[j, close - j]).downcase.delete(' ')}
        end

        # Past the `>` closing a tag whose attributes start at `j`, read as the HTML tokenizer
        # does: a value follows `=`, and a quote opens one only right there. nil when the tag
        # never closes.
        private def self.tag_end(b : Bytes, j : Int32) : Int32?
          while j < b.size
            c = b[j]
            return j + 1 if c == '>'.ord
            j = c == '='.ord ? (value_end(b, j + 1) || return) : j + 1
          end
          nil
        end

        # Past an attribute value that starts at `j`: a quoted one past its closing quote, an
        # unquoted one at the whitespace or `>` that ends it (a quote inside is data).
        private def self.value_end(b : Bytes, j : Int32) : Int32?
          while j < b.size && b[j].unsafe_chr.ascii_whitespace?
            j += 1
          end
          c = b[j]? || return
          return b.index(c, j + 1).try(&.+(1)) if c == '"'.ord || c == '\''.ord
          while j < b.size && !b[j].unsafe_chr.ascii_whitespace? && b[j] != '>'.ord
            j += 1
          end
          j
        end

        # Where the end tag `</name` that closes a raw element starts, or nil when there is none.
        private def self.end_tag(b : Bytes, name : String, i : Int32) : Int32?
          while lt = index_of(b, "</".to_slice, i)
            k = lt + 2 + name.bytesize
            return lt if ci_at?(b, lt + 2, name) && (k >= b.size || b[k].unsafe_chr.ascii_whitespace? || b[k] == '>'.ord || b[k] == '/'.ord)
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
      end
    end
  end
end
