require "../../spec_helper"
require "../../support/memory_backend"
require "../../support/saml_fixture"

include Gori::Tui

private alias Source = Gori::Tui::RepeaterView::SamlAttackSource

# What the open-site does with a pick: read the source, build from it, place the variant.
private def pick(view : RepeaterView, name : String, name_id : String = "admin") : String
  source = view.saml_attack_source.as(Source)
  xml = Gori::Saml.attacks(source.xml, name_id.presence).find!(&.name.==(name)).xml.not_nil!
  view.place_saml_attack(name, xml, source.xml, name_id)
end

private def decoded(view : RepeaterView) : String
  view.toggle_req_pane if view.req_pane == :envelope
  view.edit_buffer_text
end

private def sent_xml(view : RepeaterView) : String
  raw = String.new(view.request_bytes)
  value = raw.match!(/SAMLResponse=([^&\s]+)/)[1]
  Gori::Saml.decode_value(URI.decode_www_form(value)).not_nil![0]
end

describe "RepeaterView SAML variants" do
  xml = SamlFixture.xml
  post = Gori::Saml.encode_value(xml, :post)

  it "puts the variant into DECODED and sends it only with the request" do
    view = SamlFixture.post_tab(post)
    view.focus_pane(:request)
    status = pick(view, "forged-first")
    status.should contain("forged-first is in DECODED")
    view.req_pane.should eq(:decoded)
    SamlFixture.name_ids(sent_xml(view)).should eq(["admin", "alice@corp.test.evil.test"])
    String.new(view.request_bytes).should contain("RelayState=keep%2Bme")
  end

  describe "undo after a send" do
    wrapped = URI.encode_www_form(Base64.encode(xml))
    crlf = Gori::Saml.encode_value(SamlFixture.xml(break_at: "\r\n"), :post)
    {
      "POST"                             => -> { SamlFixture.post_tab(post) },
      "POST, base64 in lines"            => -> { SamlFixture.post_tab(wrapped) },
      "POST, raw CRLF in the base64"     => -> { SamlFixture.post_tab(Base64.encode(xml).gsub("\n", "\r\n").gsub("+", "%2B")) },
      "POST, a CRLF after the body"      => -> { SamlFixture.post_tab(post, "RelayState=x&", "\r\n") },
      "POST, CRLF in the document"       => -> { SamlFixture.post_tab(crlf) },
      "Redirect"                         => -> { SamlFixture.redirect_tab(Gori::Saml.encode_value(xml, :redirect)) },
      "Redirect, another DEFLATE output" => -> { SamlFixture.redirect_tab(SamlFixture.redirect_value(xml)) },
    }.each do |label, open|
      it "sends the captured bytes again: #{label}" do
        captured = open.call.request_bytes
        view = open.call
        pick(view, "forged-first")
        view.request_bytes.should_not eq(captured)
        # The history survives a look at the envelope, and so does the captured value.
        view.toggle_req_pane
        view.toggle_req_pane
        view.edit_undo
        view.request_bytes.should eq(captured)
        view.request_bytes.should eq(captured)
      end
    end
  end

  it "keeps a CRLF inside the document through a hand edit" do
    view = SamlFixture.post_tab(Gori::Saml.encode_value(SamlFixture.xml(break_at: "\r\n"), :post))
    view.replace_edit_buffer(decoded(view).sub("alice", "bob"))
    sent_xml(view).should contain("\r\n<saml:Assertion")
  end

  it "sends a value typed into the envelope, not the captured one, after an undo" do
    view = SamlFixture.redirect_tab(SamlFixture.redirect_value(xml))
    canonical = Gori::Saml.encode_value(xml, :redirect)
    view.replace_edit_buffer(view.edit_buffer_text.sub(/SAMLResponse=[^&]+/, "SAMLResponse=#{canonical}"))
    before = view.request_bytes
    pick(view, "forged-first")
    view.edit_undo
    view.request_bytes.should eq(before)
  end

  it "builds the second variant from the original, not from the first" do
    view = SamlFixture.post_tab(post)
    pick(view, "forged-first")
    view.request_bytes
    pick(view, "forged-last")
    SamlFixture.name_ids(decoded(view)).should eq(["alice@corp.test.evil.test", "admin"])
    source = view.saml_attack_source.as(Source)
    source.should eq(Source.new(xml, :variant, false, "admin", "forged-last"))
    view.edit_undo # back to forged-first, which is no hand edit
    view.saml_attack_source.as(Source).holds.variant?.should be_true
    view.edit_undo
    view.edit_buffer_text.should eq(xml)
  end

  it "does not stack a variant on one whose NameID was changed by hand" do
    view = SamlFixture.post_tab(post)
    pick(view, "forged-first", "")
    changed = view.edit_buffer_text.sub("alice@corp.test.evil.test", "root")
    view.replace_edit_buffer(changed)
    source = view.saml_attack_source.as(Source)
    source.xml.should eq(xml)
    source.holds.edited?.should be_true
    pick(view, "forged-last")
    SamlFixture.name_ids(view.edit_buffer_text).should eq(["alice@corp.test.evil.test", "admin"])
    view.edit_undo
    view.edit_buffer_text.should eq(changed)
  end

  it "builds from an edit made before the first pick, and after an undo to it" do
    view = SamlFixture.post_tab(post)
    edited = decoded(view).sub("<saml:Assertion", "<!--mine--><saml:Assertion")
    view.replace_edit_buffer(edited)
    pick(view, "forged-first")
    view.edit_undo
    again = edited.sub("mine", "again")
    view.replace_edit_buffer(again)
    view.saml_attack_source.as(Source).xml.should eq(again)
  end

  it "reads an envelope edit first" do
    view = SamlFixture.post_tab(post)
    pick(view, "forged-first")
    view.toggle_req_pane
    other = xml.sub("alice", "carol")
    view.replace_edit_buffer(view.edit_buffer_text.sub(/SAMLResponse=[^&]+/, "SAMLResponse=#{Gori::Saml.encode_value(other, :post)}"))
    view.saml_attack_source.as(Source).xml.should eq(other)
    view.req_pane.should eq(:envelope) # only looked at
    pick(view, "forged-last")
    SamlFixture.name_ids(sent_xml(view)).should eq(["carol@corp.test.evil.test", "admin"])
  end

  it "starts from the original at a variant reached by undo, whatever happened after it" do
    view = SamlFixture.post_tab(post)
    pick(view, "forged-first")
    view.replace_edit_buffer(xml) # the original by hand
    view.replace_edit_buffer(xml.sub("alice", "bob"))
    view.edit_undo
    view.edit_undo
    source = view.saml_attack_source.as(Source)
    source.xml.should eq(xml)
    source.holds.variant?.should be_true
  end

  it "refuses from DECODED when the parameter it would be written to is gone" do
    view = SamlFixture.post_tab(post)
    view.replace_edit_buffer("GET /acs HTTP/1.1\nHost: sp.test\n\n")
    view.toggle_req_pane
    view.saml_attack_source.should eq("the envelope no longer holds SAMLResponse")
    # DECODED may be unreadable by hand and sent; the parameter is still there to replace.
    view = SamlFixture.post_tab(post)
    pick(view, "forged-first")
    view.replace_edit_buffer("broken")
    view.request_bytes
    view.saml_attack_source.as(Source).xml.should eq(xml)
  end

  it "refuses a body framed as chunked by hand, from either pane" do
    view = SamlFixture.post_tab(post)
    body = "SAMLResponse=#{post}"
    view.replace_edit_buffer("POST /acs HTTP/1.1\r\nHost: sp.test\r\nTransfer-Encoding: chunked\r\n\r\n" \
                             "#{body.bytesize.to_s(16)}\r\n#{body}\r\n0\r\n\r\n")
    view.saml_attack_source.as(String).should contain("chunked or compressed")
    view.toggle_req_pane
    view.saml_attack_source.should be_a(String)
  end

  it "refuses in hex mode, and when the envelope holds no SAML any more" do
    view = SamlFixture.post_tab(post)
    view.replace_edit_buffer(view.edit_buffer_text.sub("SAMLResponse=", "Other="))
    view.saml_attack_source.should eq("the envelope holds no readable SAML message")
    view = SamlFixture.post_tab(post)
    view.toggle_request_hex
    view.saml_attack_source.as(String).should contain("hex mode")
  end

  it "says so when auto Content-Length will not follow the variant" do
    view = SamlFixture.post_tab(post)
    view.toggle_auto_content_length
    pick(view, "forged-first").should contain("Content-Length stays")
  end

  it "carries the original into a duplicate" do
    view = SamlFixture.redirect_tab(SamlFixture.redirect_value(xml))
    pick(view, "forged-first")
    view.flush_decoded_edits
    copy = RepeaterView.new
    copy.duplicate_from(view)
    copy.saml_attack_source.should eq(view.saml_attack_source)
  end
end
