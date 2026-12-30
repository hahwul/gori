require "../../spec_helper"
require "../../support/probe_harness"

private def gql(store, resp_body : String, *, req_body = %({"query":"{ me { nam } }"}),
                target = "/graphql", ct = "application/json", status = 200)
  probe_analyze(store, resp_head: "HTTP/1.1 #{status} OK\r\nContent-Type: #{ct}\r\n\r\n",
    content_type: ct, body: resp_body, status: status, method: "POST", target: target,
    req_headers: "Content-Type: application/json\r\n", req_body: req_body)
end

GQL_SUGGESTION_BODY = %({"errors":[{"message":"Cannot query field \\"nam\\" on type \\"User\\". Did you mean \\"name\\"?","locations":[{"line":1,"column":8}],"extensions":{"code":"GRAPHQL_VALIDATION_FAILED"}}]})

describe Gori::Probe::Passive::GraphqlSuggestions do
  it "flags a graphql-js field suggestion" do
    with_store do |store|
      det = gql(store, GQL_SUGGESTION_BODY).find { |d| d.code == "graphql_field_suggestions" }.should_not be_nil
      det.severity.should eq(Gori::Store::Severity::Low)
    end
  end

  it "uses the GraphQL response shape when Content-Type is missing, but rejects JSON parameters on other types" do
    with_store do |store|
      missing = probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", content_type: nil,
        body: GQL_SUGGESTION_BODY, status: 200, method: "POST", target: "/graphql",
        req_headers: "Content-Type: application/json\r\n", req_body: %({"query":"{ me { nam } }"}))
      probe_codes_of(missing).should contain("graphql_field_suggestions")
      profile = gql(store, GQL_SUGGESTION_BODY, ct: "application/pdf; profile=application/json")
      probe_codes_of(profile).should_not contain("graphql_field_suggestions")
    end
  end

  it "flags an argument suggestion returned with a 400 over a GET query" do
    with_store do |store|
      body = %({"errors":[{"message":"Unknown argument \\"frist\\" on field \\"Query.users\\". Did you mean \\"first\\"?"}]})
      dets = probe_analyze(store, resp_head: "HTTP/1.1 400 Bad Request\r\nContent-Type: application/graphql-response+json\r\n\r\n",
        content_type: "application/graphql-response+json", body: body, status: 400,
        target: "/graphql?query=%7Busers(frist%3A1)%7Bid%7D%7D")
      probe_codes_of(dets).should contain("graphql_field_suggestions")
    end
  end

  it "stays silent on a search API suggestion" do
    with_store do |store|
      body = %({"results":[],"suggestion":"Did you mean \\"shoes\\"?"})
      probe_codes_of(gql(store, body, req_body: %({"q":"shoez"}), target: "/api/search"))
        .should_not contain("graphql_field_suggestions")
    end
  end

  it "stays silent on a REST validator suggestion, even with an errors array" do
    with_store do |store|
      body = %({"errors":[{"message":"Unknown type \\"recurring\\" for price. Did you mean \\"one_time\\"?"}]})
      probe_codes_of(gql(store, body, req_body: %({"type":"recurring"}), target: "/v1/prices"))
        .should_not contain("graphql_field_suggestions")
    end
  end

  it "stays silent on a resolver's own business error that suggests a value" do
    with_store do |store|
      body = %({"errors":[{"message":"Coupon \\"SAVE1O\\" not found. Did you mean \\"SAVE10\\"?","path":["applyCoupon"]}],"data":null})
      probe_codes_of(gql(store, body, req_body: %({"query":"mutation { applyCoupon(code: \\"SAVE1O\\") { ok } }"})))
        .should_not contain("graphql_field_suggestions")
    end
  end

  it "stays silent on a GraphQL error with no suggestion" do
    with_store do |store|
      body = %({"errors":[{"message":"Cannot query field \\"xyz\\" on type \\"Query\\"."}]})
      probe_codes_of(gql(store, body)).should_not contain("graphql_field_suggestions")
    end
  end

  it "stays silent when the suggestion is not inside an errors array" do
    with_store do |store|
      body = %({"data":{"post":{"body":"Cannot query field \\"x\\" on type \\"Y\\". Did you mean \\"z\\"? is a common error"}}})
      probe_codes_of(gql(store, body)).should_not contain("graphql_field_suggestions")
      # Nor when an unrelated error sits beside user content that quotes the wording.
      beside = %({"data":{"issue":{"title":"Cannot query field \\"x\\" on type \\"Y\\". Did you mean \\"z\\"?"}},"errors":[{"message":"rate limited"}]})
      probe_codes_of(gql(store, beside)).should_not contain("graphql_field_suggestions")
    end
  end

  it "flags a suggestion for an input field, an enum value or a variable" do
    with_store do |store|
      {
        %q(Field \"nmae\" is not defined by type \"UserInput\". Did you mean \"name\"?),
        %q(Value \"ADMN\" does not exist in \"Role\" enum. Did you mean the enum value \"ADMIN\"?),
        %q(Variable \"$u\" got invalid value; Field \"nmae\" is not defined by type \"UserInput\". Did you mean \"name\"?),
      }.each do |message|
        probe_codes_of(gql(store, %({"errors":[{"message":"#{message}"}]}), status: 400)).should contain("graphql_field_suggestions"), message
      end
    end
  end

  it "reads the wording of graphql-ruby, graphql-core and async-graphql" do
    with_store do |store|
      [%q(Field 'nme' doesn't exist on type 'User' (Did you mean `name`?)),
       %q(Unknown field \"nme\" on type \"User\". Did you mean \"name\"?),
       %q(Enum \"Color\" cannot represent non-enum value: \"RED\". Did you mean the enum value \"RED\"?),
       %q(InputObject 'UserInput' doesn't accept argument 'nme' (Did you mean `name`?)),
       %q(No such type Usr, so it can't be a fragment condition (Did you mean `User`?)),
       %q(Field \u0027nme\u0027 is not defined by type \u0027UserInput\u0027. Did you mean \u0027name\u0027?),
      ].each do |message|
        body = %({"errors":[{"message":"#{message}"}]})
        probe_codes_of(gql(store, body)).should contain("graphql_field_suggestions"), message
      end
    end
  end

  it "reads GraphQL JSON that is labelled text or a page" do
    with_store do |store|
      body = %({"errors":[{"message":"Cannot query field \\"nam\\" on type \\"User\\". Did you mean \\"name\\"?"}]})
      ["text/plain", "text/html"].each { |ct| probe_codes_of(gql(store, body, ct: ct)).should contain("graphql_field_suggestions") }
      probe_codes_of(gql(store, "<p>#{body}</p>", ct: "text/html")).should_not contain("graphql_field_suggestions")
    end
  end

  it "leaves out a hint that only repeats the query" do
    with_store do |store|
      hint = ->(message : String) { probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n", content_type: "application/json", method: "POST", target: "/graphql",
        req_headers: "Content-Type: application/json\r\n", req_body: %({"query":"{ usr }"}), body: {errors: [{message: message}]}.to_json).count(&.code.==("graphql_field_suggestions")) }
      hint.call(%(Cannot query field "usr" on type "Query". Did you mean "user"?)).should eq(1)
      hint.call(%(Field "user" of type "User" must have a selection of subfields. Did you mean "user { ... }"?)).should eq(0)
    end
  end
end
