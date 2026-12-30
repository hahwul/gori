require "../../spec_helper"
require "../../support/probe_harness"

describe Gori::Probe::Passive::ApiDocsExposed do
  it "flags a Swagger UI / ReDoc HTML page" do
    with_store do |store|
      probe_codes_of(probe_analyze_html(store,
        %(<div id="swagger-ui"></div><script src="swagger-ui-bundle.js"></script>)))
        .should contain("api_docs_exposed")
      probe_codes_of(probe_analyze_html(store,
        %(<redoc spec-url="/openapi.json"></redoc>))).should contain("api_docs_exposed")
    end
  end

  it "flags an interactive GraphQL IDE" do
    with_store do |store|
      probe_codes_of(probe_analyze_html(store, %(<title>GraphiQL</title><script src="graphiql.min.js">)))
        .should contain("api_docs_exposed")
      probe_codes_of(probe_analyze_html(store, %(<script>GraphQLPlayground.init(document.getElementById("root"), {endpoint: "/graphql"})</script>)))
        .should contain("api_docs_exposed")
    end
  end

  it "flags an OpenAPI/Swagger spec served as JSON" do
    with_store do |store|
      json = %({"openapi":"3.0.3","info":{"title":"x"},"paths":{"/u":{}}})
      probe_codes_of(probe_analyze(store,
        resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n",
        content_type: "application/json", body: json)).should contain("api_docs_exposed")
      swagger2 = %({"swagger":"2.0","paths":{"/u":{}}})
      probe_codes_of(probe_analyze(store,
        resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n",
        content_type: "application/json", body: swagger2)).should contain("api_docs_exposed")
      vendor = %({"openapi":"3.1.0","paths":{"/v":{}}})
      probe_codes_of(probe_analyze(store,
        resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/vnd.oai.openapi+json\r\n\r\n",
        content_type: "application/vnd.oai.openapi+json", body: vendor)).should contain("api_docs_exposed")
    end
  end

  it "finds a bounded OpenAPI spec whose paths object is past the normal body prefix" do
    with_store do |store|
      padding = "x" * (Gori::Probe::Passive::Context::BODY_CAP + 1024)
      json = %({"openapi":"3.0.3","info":{"description":"#{padding}"},"paths":{"/late":{}}})
      probe_codes_of(probe_analyze(store,
        resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n",
        content_type: "application/json", body: json)).should contain("api_docs_exposed")
    end
  end

  it "does not flag ordinary pages or JSON that merely names the format" do
    with_store do |store|
      probe_codes_of(probe_analyze_html(store, "<h1>Welcome</h1><p>Our API is documented elsewhere.</p>"))
        .should_not contain("api_docs_exposed")
      # A version key with no top-level "paths" object is not a spec (prose about OpenAPI).
      probe_codes_of(probe_analyze(store,
        resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n",
        content_type: "application/json", body: %({"note":"we use openapi: 3 internally"})))
        .should_not contain("api_docs_exposed")
      pdf = %({"openapi":"3.0.3","paths":{"/embedded":{}}})
      probe_codes_of(probe_analyze(store,
        resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/pdf\r\n\r\n",
        content_type: "application/pdf; profile=application/json", body: pdf))
        .should_not contain("api_docs_exposed")
    end
  end

  it "flags a specification in YAML, or served under a file's type" do
    with_store do |store|
      yaml = "# Shop\n---\nopenapi: 3.0.3\ninfo:\n  title: Shop\npaths:\n  /users:\n    get: {}\n"
      flagged = ->(body : String, ct : String?) do
        dets = probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\n#{ct ? "Content-Type: #{ct}\r\n" : ""}\r\n", content_type: ct, body: body)
        probe_codes_of(dets).includes?("api_docs_exposed")
      end
      {"application/yaml", "text/plain", "application/octet-stream", "application/vnd.oai.openapi;version=3.0", nil}.each do |ct|
        flagged.call(yaml, ct).should be_true, ct
        flagged.call(%({"swagger":"2.0","paths":{}}), ct).should be_true, ct
      end
      flagged.call("Our API is described with\nopenapi: 3.0.3\npaths:\n", "text/plain").should be_false
      flagged.call("openapi: 3.0.3\ninfo: the paths: are elsewhere\n", "text/plain").should be_false
    end
  end

  it "flags the newer reference pages and GraphQL IDEs, not their names" do
    with_store do |store|
      {
        %(<script src="https://cdn.test/npm/@scalar/api-reference"></script>)                         => "Scalar API reference",
        %(<script src="/js?v=3&f=/swagger-ui-bundle.js"></script>)                                    => "Swagger UI",
        %(<rapi-doc spec-url="/openapi.json"></rapi-doc>)                                             => "RapiDoc API reference",
        %(<elements-api apiDescriptionUrl="/openapi.yaml">)                                           => "Stoplight Elements API reference",
        %(<script src="https://cdn.test/_latest/embeddable-sandbox.umd.production.min.js">)           => "Apollo Sandbox (interactive)",
        %(<script type="module">import{renderYogaGraphiQL}from'https://cdn.test/graphiql'</script>)   => "GraphiQL (interactive)",
        %(<script>AltairGraphQL.init({endpointURL:"/graphql"})</script>)                              => "Altair GraphQL (interactive)",
        %(<script>ReactDOM.render(React.createElement(GraphiQL, {fetcher}), root)</script>)           => "GraphiQL (interactive)",
        %(<script>/*! For license information please see redoc.standalone.js.LICENSE.txt */</script>) => "ReDoc API reference",
        %(<script>Redoc.hydrate(__redoc_state, el)</script>)                                          => "ReDoc API reference",
      }.each do |body, label|
        probe_analyze_html(store, body).select(&.code.==("api_docs_exposed")).map(&.evidence).should eq([label])
      end
      probe_codes_of(probe_analyze_html(store, "<p>We compared Scalar, RapiDoc, Altair and the Apollo Sandbox.</p>"))
        .should_not contain("api_docs_exposed")
    end
  end

  it "leaves an article that names the files or shows the calls" do
    with_store do |store|
      [
        "<p>Copy <code>swagger-ui-bundle.js</code> and <code>swagger-ui.css</code> into the static folder.</p>",
        "<pre><code>const fetcher = createGraphiQLFetcher({ url })</code></pre>",
        "<pre>&lt;script src=&quot;/graphql-playground-react/middleware.js&quot;&gt;\nGraphQLPlayground.init(root)</pre>",
        %(<a href="/blob/main/redoc.standalone.js.LICENSE.txt">redoc.standalone.js.LICENSE.txt</a>), %(<link rel="canonical" href="/search?q=swagger-ui.js">),
        "<p>Scalar.createApiReference() draws what redoc.standalone.js does.</p>",
      ].each do |body|
        probe_codes_of(probe_analyze_html(store, body)).should_not contain("api_docs_exposed"), body
      end
      probe_codes_of(probe_analyze_html(store, %(<link rel="stylesheet" href="./swagger-ui.css"><script>window.ui = SwaggerUIBundle({url: "/v2"})</script>)))
        .should contain("api_docs_exposed")
    end
  end

  it "reads a YAML specification whose keys are sorted" do
    with_store do |store|
      flagged = ->(body : String) do
        probe_codes_of(probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/yaml\r\n\r\n",
          content_type: "application/yaml", body: body)).includes?("api_docs_exposed")
      end
      flagged.call("components:\n  schemas: {}\ninfo:\n  title: Shop\nopenapi: 3.1.0\npaths:\n  /users: {}\n").should be_true
      flagged.call("services:\n  web: {}\nopenapi: 3.1.0\npaths:\n  /users: {}\n").should be_false
    end
  end

  # The second look costs another decode, so a large answer of any other shape does without it.
  it "looks past the body prefix only for a document that opens as a specification" do
    with_store do |store|
      found = ->(opening : String) do
        body = %({#{opening}"components":{"x":"#{"a" * 70_000}"},"openapi":"3.0.3","paths":{"/u":{}}})
        probe_codes_of(probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n",
          content_type: "application/json", body: body)).includes?("api_docs_exposed")
      end
      ["", %("info":{},), %("x-logo":{},), %("tags":[],)].each { |opening| {opening, found.call(opening)}.should eq({opening, true}) }
      [%("data":[],), %("id":1,)].each { |opening| {opening, found.call(opening)}.should eq({opening, false}) }
    end
  end

  it "tells the console from a page that is about it" do
    with_store do |store|
      found = ->(body : String, host : String, type : String) { probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n\r\n", content_type: type, body: body, host: host, target: "/docs/").count(&.code.==("api_docs_exposed")) }
      [%(<div id="swagger-ui"></div>), %(<div id="swagger-ui-container" class="wrap"></div>), %(<script src="/static/swagger-ui-bundle.js"></script>),
       %(<link rel="stylesheet" href="/graphiql/graphiql.min.css">), %(<link rel="modulepreload" href="/assets/graphiql.min.js">)].each do |body|
        found.call(body, "acme.test", "text/html").should eq(1), body
      end
      [%(<h2 id="swagger-ui">Swagger UI</h2>), %(<section id="swagger-ui"><h1>Swagger UI</h1></section>), %(<div class="section" id="swagger-ui">\n<h1>Swagger UI</h1></div>),
       %(<div id="swagger-ui-express-4.6.3">x</div>), %(<link rel="canonical" href="https://docs.acme.test/graphiql">),
       %(<link rel=alternate hreflang=ko href="https://docs.acme.test/ko/graphiql">)].each do |body|
        found.call(body, "acme.test", "text/html").should eq(0), body
      end
      spec = %({"openapi":"3.0.1","info":{"title":"x","version":"1"},"paths":{"/a":{"get":{}}}})
      found.call(spec, "acme.test", "application/json").should eq(1)
      found.call(spec, "raw.githubusercontent.com", "application/json").should eq(0)
      schema = ->(host : String) { probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n", content_type: "application/json", host: host, body: %({"data":{"__schema":{"queryType":{"name":"Query"},"types":[]}}})).count(&.code.==("graphql_introspection")) }
      schema.call("acme.test").should eq(1)
      schema.call("raw.githubusercontent.com").should eq(0)
    end
  end
end
