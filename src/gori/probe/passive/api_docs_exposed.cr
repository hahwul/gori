require "./rule"
require "../../media_type"

module Gori
  module Probe
    module Passive
      # API documentation / schema UIs and specs reachable in production (category "infoleak").
      # A live Swagger UI, an OpenAPI/Swagger JSON spec, or an interactive GraphQL IDE hands a
      # tester the whole endpoint inventory — every route, parameter, and auth scheme — that they
      # would otherwise have to enumerate. The interactive IDEs (GraphiQL, GraphQL Playground) are
      # worse: they let anyone run queries against the live API straight from the browser.
      #
      # Two body shapes are read, each matched on a STRUCTURAL marker (a bootstrap global, an asset
      # filename, a DOM id / custom element), never a bare product name, so a page that merely
      # mentions these tools in prose is not flagged:
      #   * HTML documents (ctx.html?) that load or start a UI or an IDE;
      #   * JSON or YAML documents (content-type gated) whose top carries the version key next to "paths".
      class ApiDocsExposed < Rule
        def info : RuleInfo
          RuleInfo.new("api_docs_exposed", "API documentation exposed",
            "Detects Swagger UI, OpenAPI/Swagger specs, and interactive GraphQL IDEs (GraphiQL, " \
            "Playground, ReDoc) reachable in production.",
            Category::INFOLEAK)
        end

        # A page that explains one of these names its files and its calls too, so a file counts where a tag
        # or an `import` loads it.
        # The address of the page itself is no file it loads (`<link rel="canonical" href="/docs/graphiql">`).
        def self.loaded(file : Regex) : Regex
          /<(?:script|link)\b(?![^<>]{0,400}?\brel\s*+=\s*+["']?(?:canonical|alternate|next|prev|bookmark|author)\b)[^<>]{0,400}?[\s"'](?:src|href)\s*+=\s*+["']?(?:[^"'<>\s]{0,300}?[^"'<>\s=])??#{file}|\b(?:from|import)\s*+\(?\s*+["'][^"'<>\s]{0,300}?#{file}/i
        end

        # {prefilter, pattern of the markup, call in a script, evidence label, severity}. The markup is an asset
        # that is loaded, a DOM id or a custom element, not the bare product name, so prose that names the
        # tool ("we disabled GraphiQL in prod") does not match.
        # Interactive IDEs are Medium (they run live queries from the browser); a static UI is Low.
        #
        # The prefilter is the literal every alternative of its patterns holds. Alone it is one
        # anchored pass, where the alternation gives PCRE nothing to skip on: over an 18 KB page
        # four patterns cost 45µs and their literals 3µs. Two leave out their first letters
        # on purpose. Under `/i`, `s` also matches U+017F, and a literal opening on it is scanned
        # byte by byte (14µs for `swagger`).
        class_getter html_signatures : Array({Regex, Regex?, Regex?, String, Store::Severity}) do
          ([
            {/graphql-?playground/i, loaded(/graphql-playground/i), /GraphQLPlayground\s*\.\s*init\s*\(/i,
             "GraphQL Playground (interactive)", Store::Severity::Medium},
            {/graphiql/i, loaded(/(?:graphiql(?:\.min)?\.(?:js|css)|@graphiql\/|\/graphiql["'@])/i),
             /(?:renderGraphiQL|GraphiQL\.createFetcher|createGraphiQLFetcher|renderYogaGraphiQL)\s*\(|createElement\(\s*GraphiQL\b/i,
             "GraphiQL (interactive)", Store::Severity::Medium},
            {/embeddable-sandbox/i, loaded(/embeddable-sandbox\.umd/i), nil,
             "Apollo Sandbox (interactive)", Store::Severity::Medium},
            {/altairgraphql/i, nil, /AltairGraphQL\.init\s*\(/i,
             "Altair GraphQL (interactive)", Store::Severity::Medium},
            {/wagger-?ui/i, /#{loaded(/swagger-ui[^"'<>\s\/]{0,40}\.(?:js|css)/i)}|<(?:div|section|main)\b[^<>]{0,200}?\bid\s*+=\s*+["']?swagger-ui(?:-(?:container|root|app))?(?![\w\-.])[^<>]{0,200}+>(?!\s*+<h[1-6]\b)/i, /SwaggerUIBundle\s*\(/i,
             "Swagger UI", Store::Severity::Low},
            {/edoc/i, /<redoc[\s>]|#{loaded(/redoc(?:\.standalone)?(?:\.min)?\.js/i)}|\bplease\s++see\s++redoc\.standalone\.js\.LICENSE/i, /Redoc\.(?:init|hydrate)\s*\(/i,
             "ReDoc API reference", Store::Severity::Low},
            {/api-?reference/i, loaded(/@scalar\/api-reference/i), /Scalar\.createApiReference\s*\(/i,
             "Scalar API reference", Store::Severity::Low},
            {/<rapi-doc/i, /<rapi-doc[\s>]/i, nil, "RapiDoc API reference", Store::Severity::Low},
            {/<elements-api/i, /<elements-api[\s>]/i, nil, "Stoplight Elements API reference", Store::Severity::Low},
          ] of {Regex, Regex?, Regex?, String, Store::Severity}).map do |(prefilter, markup, call, label, severity)|
            {Utf8.tolerant(prefilter), Utf8.tolerant(markup), Utf8.tolerant(call), label, severity}
          end
        end

        # OpenAPI 3 (`"openapi": "3…"`) or Swagger 2 (`"swagger": "2…"`) next to a top-level
        # "paths" object. Requiring "paths" keeps a JSON response that merely carries an "openapi"
        # field out. (A spec larger than Context::BODY_CAP whose "paths" sits past the 64 KiB cap
        # is a known miss — requiring "paths" is the deliberate low-FP trade.)
        class_getter spec_version : Regex { Utf8.tolerant(/"openapi"\s*:\s*"3|"swagger"\s*:\s*"2/) }
        class_getter spec_paths : Regex { Utf8.tolerant(/"paths"\s*:/) }

        # What a specification's first member is called, whichever order it was written in. A large
        # document is read past its first 64 KiB only when it opens so: that decode was half of what
        # a big JSON answer cost.
        class_getter spec_opening : Regex do
          Utf8.tolerant(/\A\x{FEFF}?\s*+\{\s*+"(?:openapi|swagger|info|paths|components|servers|security|tags|webhooks|externalDocs|definitions|parameters|responses|securityDefinitions|basePath|host|schemes|consumes|produces|jsonSchemaDialect|x-[^"\\]{1,64})"/)
        end

        # The same document in YAML, which no server agrees on a type for: a key of the first level opens the
        # file, behind comments, and the version and `paths` are two more. A writer that sorts its keys puts
        # `components` first.
        class_getter yaml_opening : Regex do
          Utf8.tolerant(/\A\x{FEFF}?(?:[ \t]*+(?:#[^\n]*+|---[ \t]*+)?\r?\n)*+["']?(?:openapi|swagger|info|paths|components|servers|security|tags|webhooks|externalDocs|definitions|parameters|responses|securityDefinitions|basePath|host|schemes|consumes|produces|jsonSchemaDialect|x-[\w\-]{1,64}+)["']?[ \t]*:/)
        end
        class_getter yaml_version : Regex { Utf8.tolerant(/^["']?(?:openapi["']?[ \t]*:[ \t]*["']?3|swagger["']?[ \t]*:[ \t]*["']?2)\./m) }
        class_getter yaml_paths : Regex { Utf8.tolerant(/^["']?paths["']?[ \t]*:/m) }

        # Types a server sends a specification under besides JSON's own.
        FILE_TYPES = Set{"text/plain", "application/octet-stream", "binary/octet-stream", "text/yaml", "text/x-yaml", "text/vnd.yaml",
                         "application/yaml", "application/x-yaml", "application/vnd.oai.openapi"}

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless ctx.response
          return check_file(ctx, acc) if spec_file?(ctx)
          json = Gori::MediaType.json_document?(ctx.content_type)
          # Only an HTML document (a UI page) or a JSON body (a spec) can carry these markers.
          # Gating here keeps body_text off images/binaries and keeps the spec regex off every
          # HTML page and JS bundle (where an embedded example spec would otherwise false-fire).
          return unless ctx.html? || json
          text = ctx.body_text
          return if text.nil? || text.empty?

          return check_page(ctx, acc, text) if ctx.html?
          check_json(ctx, acc, text) if ctx.body_capped? || ctx.sieve.may?(ApiDocsExposed.spec_version)
        end

        private def check_page(ctx : Context, acc : Array(Detection), text : String) : Nil
          ApiDocsExposed.html_signatures.each do |(prefilter, markup, call, label, severity)|
            next unless ctx.sieve.may?(prefilter) && prefilter.matches?(text)
            next unless markup.try(&.matches?(text)) || (call && ctx.client_code.any? { |code| call.matches?(code) })
            return emit(acc, ctx, label, severity)
          end
        end

        private def spec_file?(ctx : Context) : Bool
          return true unless low = ctx.ct_low
          type = Gori::MediaType.essence(low) || return false
          FILE_TYPES.includes?(type)
        end

        private def check_file(ctx : Context, acc : Array(Detection)) : Nil
          return unless text = ctx.text_file_body
          if text.lstrip.starts_with?('{')
            check_json(ctx, acc, text)
          elsif ApiDocsExposed.yaml_opening.matches?(text) && ApiDocsExposed.yaml_version.matches?(text) && ApiDocsExposed.yaml_paths.matches?(text)
            emit(acc, ctx, "OpenAPI/Swagger specification", Store::Severity::Low)
          end
        end

        private def check_json(ctx : Context, acc : Array(Detection), text : String) : Nil
          # A normal JSON response stays on the shared 64 KiB prefix. Only a capped prefix
          # that does not already contain the complete structural pair gets the bounded second
          # look, preventing broad large-body work while recovering late `paths` objects.
          if ctx.body_capped? && ApiDocsExposed.spec_opening.matches?(text) && !(ApiDocsExposed.spec_version.matches?(text) && ApiDocsExposed.spec_paths.matches?(text))
            text = ctx.structured_body_text
          end
          return unless text && ApiDocsExposed.spec_version.matches?(text) && ApiDocsExposed.spec_paths.matches?(text)
          emit(acc, ctx, "OpenAPI/Swagger specification", Store::Severity::Low)
        end

        # What a repository or a package has is a file of its author's, not the interface of the server.
        private def emit(acc : Array(Detection), ctx : Context, label : String, sev : Store::Severity) : Nil
          return if OpsEndpoint.code_host?(ctx.host) || SourceMap.package_host?(ctx.host, ctx.req.target)
          acc << Detection.new("api_docs_exposed", Category::INFOLEAK, ctx.host, ctx.url,
            "API documentation or schema exposed", sev, label, ctx.fid)
        end
      end
    end
  end
end
