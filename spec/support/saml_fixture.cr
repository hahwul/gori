require "base64"
require "compress/deflate"
require "uri"

# A SAML response with a signed assertion, and a Repeater tab holding it, for the specs of the
# TUI's variant picker. The digest is not real: nothing here verifies it.
module SamlFixture
  extend self

  SIGNATURE = %(<ds:Signature xmlns:ds="http://www.w3.org/2000/09/xmldsig#"><ds:SignedInfo><ds:Reference URI="#_a1"><ds:Transforms>) +
              %(<ds:Transform Algorithm="http://www.w3.org/2001/10/xml-exc-c14n#"/></ds:Transforms></ds:Reference></ds:SignedInfo></ds:Signature>)

  def xml(signature : String = SIGNATURE, break_at : String = "", name : String = "alice@corp.test.evil.test") : String
    %(<samlp:Response xmlns:samlp="urn:oasis:names:tc:SAML:2.0:protocol" xmlns:saml="urn:oasis:names:tc:SAML:2.0:assertion" ID="_r1">) +
      %(#{break_at}<saml:Assertion ID="_a1">#{signature}<saml:Subject><saml:NameID>#{name}</saml:NameID></saml:Subject></saml:Assertion></samlp:Response>)
  end

  def name_ids(xml : String) : Array(String)
    xml.scan(/<saml:NameID>(.*?)<\/saml:NameID>/).map(&.[1])
  end

  # The same document from another DEFLATE encoder: one stored block, nothing compressed.
  def redirect_value(xml : String) : String
    size = xml.bytesize.to_u16
    io = IO::Memory.new
    io.write_byte(1_u8)
    io.write_bytes(size, IO::ByteFormat::LittleEndian)
    io.write_bytes(~size, IO::ByteFormat::LittleEndian)
    io << xml
    URI.encode_www_form(Base64.strict_encode(io.to_slice))
  end

  def post_tab(value : String, before = "", after = "&RelayState=keep%2Bme") : Gori::Tui::RepeaterView
    body = "#{before}SAMLResponse=#{value}#{after}"
    tab("POST", "/acs", body)
  end

  def redirect_tab(value : String) : Gori::Tui::RepeaterView
    tab("GET", "/acs?SAMLResponse=#{value}&RelayState=keep%2Bme", nil)
  end

  private def tab(method : String, target : String, body : String?) : Gori::Tui::RepeaterView
    length = body ? "Content-Length: #{body.bytesize}\r\n" : ""
    head = "#{method} #{target} HTTP/1.1\r\nHost: sp.test\r\n#{length}\r\n".to_slice
    row = Gori::Store::FlowRow.new(id: 1_i64, created_at: 0_i64, scheme: "https", method: method, host: "sp.test",
      port: 443, target: target, status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete)
    detail = Gori::Store::FlowDetail.new(row, "HTTP/1.1", head, body.try(&.to_slice), nil, nil)
    view = Gori::Tui::RepeaterView.new
    view.load_saml(detail, Gori::Saml.from_flow(target, head, body.try(&.to_slice), nil, nil).not_nil!)
    view
  end
end
