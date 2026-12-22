require "../spec_helper"

private SAML_XML = <<-XML
  <samlp:Response xmlns:samlp="urn:oasis:names:tc:SAML:2.0:protocol" xmlns:saml="urn:oasis:names:tc:SAML:2.0:assertion" ID="_r1"><saml:Assertion ID="_a1"><ds:Signature xmlns:ds="http://www.w3.org/2000/09/xmldsig#"><ds:SignedInfo><ds:Reference URI="#_a1"/></ds:SignedInfo></ds:Signature><saml:Subject><saml:NameID>alice</saml:NameID></saml:Subject></saml:Assertion></samlp:Response>
  XML

private def saml_flow(store, body : String, target = "/acs", extra = "") : Int64
  store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: "sp.test", port: 443, method: "POST", target: target,
    http_version: "HTTP/1.1", body: body.to_slice, source: Gori::FlowSource::Kind::Proxy,
    head: "POST #{target} HTTP/1.1\r\nHost: sp.test\r\n#{extra}Content-Length: #{body.bytesize}\r\n\r\n".to_slice))
end

private def saml_call(store, **args) : Gori::MCP::Tools::Result
  tools_for(store).call("saml_attacks", JSON.parse(args.to_json))
end

describe "MCP saml_attacks" do
  it "lists the variants, then saves one as a repeater without touching the capture" do
    with_store do |store|
      body = "SAMLResponse=#{Gori::Saml.encode_value(SAML_XML, :post)}&RelayState=keep%2Bme"
      id = saml_flow(store, body)
      items = JSON.parse(saml_call(store, flow_id: id).text)["items"].as_a
      items.map(&.["name"].as_s).should eq(Gori::Saml::ATTACK_NAMES)
      store.repeaters_mcp.should be_empty

      reply = JSON.parse(saml_call(store, flow_id: id, attack: "forged-first", name_id: "admin").text)
      saved = String.new(store.get_repeater(reply["id"].as_i64).not_nil!.request)
      head, _, sent = saved.partition("\r\n\r\n")
      sent.should end_with("&RelayState=keep%2Bme")
      head.should contain("Content-Length: #{sent.bytesize}")
      Gori::Saml.locate_response(sent).should eq(
        Gori::Saml.attacks(SAML_XML, "admin").find!(&.name.==("forged-first")).xml)
      String.new(store.get_flow(id).not_nil!.request_body.not_nil!).should eq(body)
    end
  end

  it "refuses a message it cannot rewrite, and saves nothing" do
    with_store do |store|
      post = Gori::Saml.encode_value(SAML_XML, :post)
      {
        saml_flow(store, "a=1")                                                          => "no SAML message",
        saml_flow(store, "SAMLRequest=#{post}")                                          => "SAMLRequest",
        saml_flow(store, "SAMLResponse=#{Gori::Saml.encode_value(SAML_XML, :redirect)}") => "Redirect binding",
        saml_flow(store, "", target: "/acs?SAMLResponse=#{post}")                        => "outside the form body",
        saml_flow(store, "SAMLResponse=#{Gori::Saml.encode_value("<a/>", :post)}")       => "not a SAML 2.0 Response",
      }.each do |id, why|
        result = saml_call(store, flow_id: id, attack: "forged-first")
        result.is_error.should be_true, why
        result.text.should contain(why)
      end
      id = saml_flow(store, "SAMLResponse=#{post}")
      saml_call(store, flow_id: id, attack: "response-in-extensions").text.should contain("does not fit")
      bare = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "sp.test", port: 443, method: "POST", target: "/acs",
        http_version: "HTTP/1.1", body: "SAMLResponse=#{post}".to_slice, source: Gori::FlowSource::Kind::Proxy,
        head: "POST /acs HTTP/1.1\nHost: sp.test\nContent-Length: 9\n\n".to_slice))
      saml_call(store, flow_id: bare, attack: "forged-first").text.should contain("CRLF CRLF")
      saml_call(store, flow_id: id, attack: "nope").text.should contain("unknown attack")
      store.repeaters_mcp.should be_empty
    end
  end
end
