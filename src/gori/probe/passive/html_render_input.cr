require "./rule"
require "./sent"

module Gori
  module Probe
    module Passive
      # A page or a client that sends HTML and gets a PDF or a picture of it back. A browser on the server
      # drew it, and that browser also runs `<script>` and loads `<iframe src=file:///etc/passwd>` or the
      # cloud's metadata address, unless somebody forbade it. Low: the rule sees that the client writes the
      # document, not what the renderer allows. The evidence names the renderer where the PDF does.
      class HtmlRenderInput < Rule
        def info : RuleInfo
          RuleInfo.new("html_render_input", "Client HTML rendered on the server",
            "Flags a request whose HTML comes back as a PDF or an image, drawn by a renderer on the server.",
            Category::INFOLEAK)
        end

        class_getter markup : Regex { Utf8.tolerant(/(?:<|\\u003c|%3c)(?:!doctype|html|head|body|div|table|section|article|style|h[1-6]|p|span|img|ul|ol|strong|center|svg)(?:[\s>\/]|\\[nrtu]|%[023][0-9a-f]|\+)/i) }
        class_getter closed : Regex { Utf8.tolerant(/(?:<\\?\/|\\u003c\\?(?:\/|\\?u002f)|%3c(?:\/|%2f))[a-z]/i) }
        class_getter producer : Regex { /\/(Producer|Creator)\s{0,4}\(((?:[^()\\]|\\.){2,120})\)/ }
        class_getter packed_pdf : Regex { Utf8.tolerant(/"(?:data:application\/pdf;base64,)?JVBERi0/) }

        PDF       = "%PDF-".to_slice
        PDF_START = 16 * 1024
        class_getter field : Regex { Utf8.tolerant(/"([\w.\-]{1,64})"\s{0,4}:\s{0,4}"(?:\s|\\[nrt]){0,16}(?:<|\\u003c)|(?:\A|&)([\w.\-]{1,64})=(?:\+|%20|%0[ad]){0,16}(?:<|%3c)/i) }
        class_getter sent_picture : Regex { Utf8.tolerant(/^content-type:\s{0,8}image\//im) }
        PACKED = "JVBERi0"
        # A form whose files stand in front of its document.
        FORM_CAP = 64 * 1024
        # A tracking pixel is smaller than any picture of a page.
        MIN_IMAGE = 1024

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless ctx.response.try(&.status).in?(200, 201) && (made = made(ctx)) && (app = ctx.app)
          return unless (text = document(app)) && markup?(written(text)) && !HtmlRenderInput.graph.matches?(text) && !Sent.report?(app)
          # A document or a picture that the client sent, sent back.
          return if text.includes?(PACKED) || text.includes?("%PDF-") || (made.starts_with?("image/") && HtmlRenderInput.sent_picture.matches?(text))
          acc << Detection.new("html_render_input", Category::INFOLEAK, ctx.host, ctx.url,
            "Server renders HTML that the client sends", Store::Severity::Low,
            evidence_text("#{source(app, text)} -> #{made}", 160), ctx.fid)
        end

        private def markup?(text : String) : Bool
          HtmlRenderInput.markup.matches?(text) && HtmlRenderInput.closed.matches?(text)
        end

        # A document may be longer than what other rules read of a request.
        private def document(app : Context) : String?
          body = app.detail.request_body
          return app.input_text if body.nil? || body.empty?
          type = app.req.headers.get?("Content-Type")
          return Utf8.text(body[0, {body.size, FORM_CAP}.min]) if MediaType.multipart?(type)
          app.request_body_text if type.nil? || type.starts_with?("text/plain") || MediaType.html_document?(type) || MediaType.json?(type) || MediaType.form_urlencoded?(type)
        end

        class_getter part : Regex { Utf8.tolerant(/^--[^\r\n]{1,72}\r?$/m) }
        class_getter binary : Regex { Utf8.tolerant(/^content-type:\s{0,8}(?!text\/)[\w.+\-]+\//im) }
        # Graphviz, whose labels look like HTML.
        class_getter graph : Regex { /\A\s{0,64}(?:strict\s{1,8})?(?:di)?graph\b/i }

        # A type that a page may have given its HTML: a browser calls `new Blob([html])` an octet stream.
        class_getter loose : Regex { Utf8.tolerant(/^content-type:\s{0,8}application\/(?:octet-stream|xml|(?:[\w.\-]{1,32}\+)?(?:json|xml))(?![\w.+\-])/im) }
        class_getter opening : Regex { Utf8.tolerant(/\r?\n\r?\n[\s\x{FEFF}]{0,64}[<{\["]/) }

        # The parts of a form that are text: the bytes of a PDF hold a `<p ` now and then.
        private def written(form : String) : String
          return form unless HtmlRenderInput.binary.matches?(form)
          form.split(HtmlRenderInput.part).select { |part| text?(part[0, 1024]) }.join("\n")
        end

        # By the type of the part, and by its first character where the type says little.
        private def text?(part : String) : Bool
          !HtmlRenderInput.binary.matches?(part) || (HtmlRenderInput.loose.matches?(part) && HtmlRenderInput.opening.matches?(part))
        end

        private def source(app : Context, text : String) : String
          input = app.inputs.find { |field| markup?(field.value) }
          return "#{input.name} (#{input.where})" if input
          # A long body is not read as named values.
          return "HTML in the body" unless m = HtmlRenderInput.field.match(text)
          m[1]? ? "#{m[1]} (JSON)" : "#{m[2]} (form)"
        end

        # What came back, nil when it is neither a PDF nor a picture.
        private def made(ctx : Context) : String?
          type = ctx.ct_low || ""
          return picture(ctx, type) if type.starts_with?("image/")
          return pdf(ctx) if (start = ctx.body_start(PDF.size)) && start == PDF
          return "PDF" if ctx.body_start(PACKED.bytesize) == PACKED.to_slice
          "PDF" if MediaType.json?(type) && ctx.sieve.may?(HtmlRenderInput.packed_pdf) && ctx.body_text.try { |text| HtmlRenderInput.packed_pdf.matches?(text) }
        end

        private def picture(ctx : Context, type : String) : String?
          return unless {"image/png", "image/jp", "image/webp"}.any? { |kind| type.starts_with?(kind) }
          type.partition(';')[0].strip if (ctx.detail.response_body.try(&.size) || 0) >= MIN_IMAGE
        end

        # `PDF by HeadlessChrome / Skia/PDF m120`. wkhtmltopdf writes its name in UTF-16.
        private def pdf(ctx : Context) : String
          names = [] of String
          Utf8.text(ctx.body_start(PDF_START) || PDF).scan(HtmlRenderInput.producer) do |m|
            name = m[2].gsub(/\\\d{3}|[^\x20-\x7e]/, "").gsub(/\\(.)/, "\\1").strip
            names << name[0, 48] unless name.empty? || names.includes?(name)
            break if names.size >= 2
          end
          names.empty? ? "PDF" : "PDF by #{names.join(" / ")}"
        end
      end
    end
  end
end
