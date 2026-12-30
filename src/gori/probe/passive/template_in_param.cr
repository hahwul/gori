require "./rule"
require "./sent"
require "./site"

module Gori
  module Probe
    module Passive
      # An application that sends its server a template to fill in: `Hi {{ user.first_name }}` for a mail,
      # `{% if order.paid %}…{% endif %}` for an invoice. What the engine lets a template do is what its author
      # may do on the server, from reading its settings to running commands (template injection). Low.
      #
      # Text with braces in it is not a template yet: a comment on Jinja, a page of a handbook, a translation, a
      # workflow. So the address or the parameter has to say template, or one of the things that are made of one
      # (`/mail-templates/3`, `/newsletters/preview`), and the expression has to be more than a word to replace:
      # a path (`user.name`), a filter, a call, a block. `{{first_name}}` alone is most often replaced as text.
      # What the browser fills in is no template of the server's: a chart's tooltip, a table's link, a diagram.
      class TemplateInParam < Rule
        def info : RuleInfo
          RuleInfo.new("template_in_param", "Server-side template in request parameter",
            "Flags a request that sends a template with expressions ({{ user.name }}, {% if %}, <%= %>) for the server to render.",
            Category::INFOLEAK)
        end

        class_getter gate : Regex { Utf8.tolerant(/\{\{|\{%|<%|\\u003c%|%7B(?:%7B|%25)|%3C%25|\$\{|%24%7B/i) }

        NAME = "[A-Za-z_][\\w\\-]{0,63}"
        # Jinja, Twig, Liquid, Handlebars, ERB and EJS, FreeMarker and other `${…}`.
        class_getter expression : Regex do
          # Not a word that an advertiser's network fills in.
          path = /(?!(?:campaign|adset|ad)\.(?:name|id)(?![\w.]))#{NAME}(?:\.#{NAME}|\[[^\[\]{}]{1,64}\]){1,8}/
          call = /#{NAME}(?:\.#{NAME}){0,8}\([^{}]{0,200}\)/
          # Not a named argument, which a wiki's template has: `{{Cite web|url=…}}`.
          filter = /[^{}|]{1,200}\|\s{0,4}[A-Za-z_][\w\-]{0,63}+(?!\s{0,4}=)[^{}]{0,200}/
          curly = /(?<!\$)\{\{\{?[~\-]?\s{0,8}(?:#{path}|#{call}|#{filter}|[#^]\s{0,4}#{NAME}[^{}]{0,200})\s{0,8}[~\-]?\}\}/
          block = /\{%[\-+]?\s{0,8}(?:if|for|set|assign|include|extends|block|macro|unless|case|capture|with|raw|autoescape)\s[^{}%]{0,200}%\}/
          # `<%body%>` is a mail service's own word.
          erb = /<%(?!\s{0,8}\w{1,64}\s{0,8}%>)[=\-]?\s{0,8}[^%<>]{1,200}%>/
          dollar = /\$\{\s{0,8}(?:#{path})(?:\s{0,4}[!?][^{}]{0,64})?\s{0,8}\}/
          /#{curly}|#{block}|#{erb}|#{dollar}/
        end

        # These see an address with its humps taken apart. What is made of a template, or tries one out.
        class_getter made_of : Regex { /(?<![a-z])(?:[a-z]+[\-_])?templates?(?![a-z])|(?<![a-z])(?:render|mail-?_?merge|newsletters?|campaigns?|broadcasts?|autoresponders?)(?![a-z])|(?<![a-z])(?:e-?mails?|mails?|sms|notifications?|invoices?|receipts?|certificates?)[\/\-_](?:[\w\-]{1,64}\/)?(?:preview|test|design|layout|body|content)s?(?![a-z])|(?<![a-z])(?:contracts?|letters?|documents?|pdf|reports?|labels?)[\/\-_](?:[\w\-]{1,64}\/)?(?:preview|design|layout)s?(?![a-z])/ }
        class_getter called : Regex { /\Atemplates?(?:body|html|text|content|source|string|data)?\z|\A(?:e?mail|sms|html|subject|body|message|text|invoice|receipt|notification|letter|document|report|content|page|email\w{1,12}|mail\w{1,12})templates?(?:body|html|text|content|source|string|data)?\z/ }

        # Where such text is written about, translated or run by something else than a template engine.
        class_getter elsewhere : Regex { /(?<![a-z])(?:workflows?|pipelines?|automations?|translations?|translate|locales?|i18n|l10n|collections?|snippets?|gists?|pastes?|prompts?|completions?|chats?|agents?|comments?|posts?|articles?|docs|wiki|issues?|tickets?|questions?|answers?|threads?|topics?|playground|sandbox|repos(?:itories)?|commits?|files|tags|triggers|dashboards?|cards?|charts?|maps?|panels?|widgets?|visuali[sz]ations?|markdown|markup|latex|katex|math|diagrams?|mermaid|kroki|plantuml|(?:job|code|project|starter|issue)[\-_]templates?|problems?|lessons?|playbooks?|ansible|helm)(?![a-z])/ }
        class_getter written : Regex { /\A(?:e?mail|sms)(?:body|html|content|subject|text)\z/ }
        # Where one person writes to another, of braces, too.
        class_getter correspondence : Regex { /(?<![a-z\-])(?:messages?|mails?|e-?mails?|inbox|mailbox(?:es)?|repl(?:y|ies)|conversations?|support|helpdesk)(?![a-z])/ }
        # An address, or a query to be put behind one, once its expressions are a word.
        class_getter link : Regex { /\A\s{0,8}(?=[^\s<>]*[\/=])[^\s<>]+(?:\s{1,4}[\w\-]{1,32})?\s{0,8}\z/ }
        class_getter slot : Regex { /\{\{[^{}]{0,200}\}\}|\$\{[^{}]{0,200}\}/ }
        # Text of another language, which has such braces of its own.
        class_getter code : Regex { /(?:\A|[^a-z])(?:code|latex|tex|math|formula|markdown|diagram|css)(?:\z|[^a-z])|(?:code|latex|formula|markdown)\z|\.(?:vue|jsx?|tsx?|html?|svelte|php|md)\z/i }

        MAX_VALUE = 16 * 1024

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless (app = ctx.app) && app.req.method.in?("POST", "PUT", "PATCH") && Sent.taken?(app)
          return unless (text = app.input_text) && TemplateInParam.gate.matches?(text)
          return unless found = templates(app)
          return if found.empty? || Site.sender(app) || Sent.report?(app)
          acc << Detection.new("template_in_param", Category::INFOLEAK, ctx.host, ctx.url,
            "Client writes a template that the server renders", Store::Severity::Low, found.uniq!.first(3).join(", "), ctx.fid)
        end

        # The inputs that hold a template, as the evidence names them: nil where such text is no template.
        private def templates(app : Context) : Array(String)?
          operation = Sent.operation(app.inputs)
          places = [Sent.path(app), operation.try(&.names)].compact.map { |name| Sent.plain(name) }
          return if operation.try(&.query?) || places.any? { |place| TemplateInParam.elsewhere.matches?(place) }
          made = places.any? { |place| TemplateInParam.made_of.matches?(place) }
          app.inputs.compact_map do |input|
            next if input.where == "query" || document?(input, operation)
            next unless made || called?(Sent.bare(input.name), places)
            next unless expression = expression(input)
            "#{evidence_text(input.name, 32)} (#{input.where}): #{evidence_text(expression, 48)}"
          end
        end

        private def expression(input : Context::Input) : String?
          return if input.value.bytesize > MAX_VALUE || TemplateInParam.code.matches?(input.name)
          return unless m = TemplateInParam.expression.match(input.value)
          # A backtick makes `${user.name}` JavaScript.
          m[0] unless link?(input.value) || (m[0].starts_with?('$') && input.value.includes?('`'))
        end

        private def called?(name : String, places : Array(String)) : Bool
          TemplateInParam.called.matches?(name) ||
            (TemplateInParam.written.matches?(name) && places.none? { |place| TemplateInParam.correspondence.matches?(place) })
        end

        private def link?(value : String) : Bool
          TemplateInParam.link.matches?(value.gsub(TemplateInParam.slot, "x"))
        end

        # The document of a GraphQL request, which is full of braces itself.
        private def document?(input : Context::Input, operation : Sent::Operation?) : Bool
          !operation.nil? && input.path.in?("query", "[].query")
        end
      end
    end
  end
end
