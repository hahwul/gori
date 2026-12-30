require "../../spec_helper"
require "../../support/probe_harness"
require "base64"

private HIGH   = Gori::Store::Severity::High
private MEDIUM = Gori::Store::Severity::Medium
private LOW    = Gori::Store::Severity::Low

private LIMITED = %(<saml:Conditions NotOnOrAfter="2026-12-30T00:05:00Z"><saml:AudienceRestriction><saml:Audience>https://sp.test</saml:Audience></saml:AudienceRestriction></saml:Conditions>)

private def signature(algorithm = "http://www.w3.org/2001/04/xmldsig-more#rsa-sha256", digest = "http://www.w3.org/2001/04/xmlenc#sha256")
  %(<ds:Signature xmlns:ds="http://www.w3.org/2000/09/xmldsig#"><ds:SignedInfo><ds:SignatureMethod Algorithm="#{algorithm}"/><ds:Reference URI="#_a"><ds:DigestMethod Algorithm="#{digest}"/></ds:Reference></ds:SignedInfo></ds:Signature>)
end

private def response_xml(inside : String = LIMITED, outside : String = "", assertion = true)
  body = assertion ? %(<saml:Assertion ID="_a" Version="2.0"><saml:Issuer>https://idp.test</saml:Issuer><saml:Subject><saml:NameID>ann@acme.test</saml:NameID></saml:Subject>#{inside}</saml:Assertion>) : ""
  %(<samlp:Response xmlns:samlp="urn:oasis:names:tc:SAML:2.0:protocol" xmlns:saml="urn:oasis:names:tc:SAML:2.0:assertion" ID="_r" Version="2.0">#{outside}#{body}</samlp:Response>)
end

private def saml(store, xml : String, *, status = 302, headers = "Location: /home\r\nSet-Cookie: PHPSESSID=8d1f0c2b7a6e5d4c3b2a; HttpOnly\r\n")
  detail = probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\n#{headers}\r\n", status: status, content_type: nil, target: "/saml/acs?x=1",
    method: "POST", req_headers: "Content-Type: application/x-www-form-urlencoded\r\n",
    req_body: "SAMLResponse=#{URI.encode_www_form(Base64.strict_encode(xml))}&RelayState=%2F")
  probe_check(Gori::Probe::Passive::SamlWeakAssertion.new, detail).map { |d| {d.code, d.severity, d.evidence} }
end

describe Gori::Probe::Passive::SamlWeakAssertion do
  it "tells a refusal in an address from a word that looks like one" do
    with_store do |store|
      cookie = "Set-Cookie: PHPSESSID=8d1f0c2b7a6e5d4c3b2a\r\n"
      {"/courses/401", "/problem.do", "/nav_to.do?uri=problem_list.do", "/dashboard?logoutUrl=%2Fbye", "/app?expired=0", "/bad-debts", "/tickets/500"}.each do |to|
        saml(store, response_xml, headers: "Location: #{to}\r\n#{cookie}").map(&.[1]).should eq([HIGH]), to
      end
      page = ->(body : String) do
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n#{cookie}\r\n", target: "/saml/acs", method: "POST", body: body,
          req_headers: "Content-Type: application/x-www-form-urlencoded\r\n", req_body: "SAMLResponse=#{URI.encode_www_form(Base64.strict_encode(response_xml))}")
        probe_check(Gori::Probe::Passive::SamlWeakAssertion.new, detail).map(&.severity)
      end
      [%(<body onload="window.location.href='/app'">), %(<script>setTimeout("location.href='/app'", 500);</script>), "<script>window.location = `/app`;</script>",
       "<script>window.opener.location.href='/app';window.close();</script>", %(<meta http-equiv="refresh" content="0; url = /app">)].each do |body|
        page.call(body).should eq([HIGH]), body
      end
      page.call(%(<script>var error="User not provisioned";location.href="/start?m=1"</script>)).should be_empty
    end
  end

  it "takes an alert for a refusal, and a link to sign out for none" do
    with_store do |store|
      page = ->(body : String) do
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nSet-Cookie: PHPSESSID=8d1f0c2b7a6e5d4c3b2a\r\n\r\n", target: "/saml/acs", method: "POST",
          body: body, req_headers: "Content-Type: application/x-www-form-urlencoded\r\n", req_body: "SAMLResponse=#{URI.encode_www_form(Base64.strict_encode(response_xml))}")
        probe_check(Gori::Probe::Passive::SamlWeakAssertion.new, detail).map(&.severity)
      end
      page.call("<script>alert('Authentication failed');location.href='/portal';</script>").should be_empty
      page.call(%(<script>alert("Access denied");window.location.href="/portal"</script>)).should be_empty
      page.call(%(<script>location.href="/portal"</script><a href="/logout">Log out</a>)).should eq([HIGH])
      page.call(%(<meta content="0;url=/app" http-equiv="refresh">)).should eq([HIGH])
    end
  end

  it "judges the address that a page or a redirect leads to" do
    with_store do |store|
      cookie = "Set-Cookie: PHPSESSID=8d1f0c2b7a6e5d4c3b2a\r\n"
      page = ->(body : String) do
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n#{cookie}\r\n", target: "/saml/acs", method: "POST", body: body,
          req_headers: "Content-Type: application/x-www-form-urlencoded\r\n", req_body: "SAMLResponse=#{URI.encode_www_form(Base64.strict_encode(response_xml))}")
        probe_check(Gori::Probe::Passive::SamlWeakAssertion.new, detail).map(&.severity)
      end
      {"<script>window.location.href='/login'</script>", %(<meta http-equiv="refresh" content="0;url=/login">),
       %(<h1>Something went wrong</h1><button onclick="location.href='/'">Back</button>), %(<script>var allocation = "/x"</script><p data-location="nl">Hi</p>)}.each do |body|
        page.call(body).should be_empty, body
      end
      page.call("<script>try{window.top.location='/home'}catch(error){}</script>").should eq([HIGH])
      page.call(%(<meta http-equiv="refresh" content="0; url=/home">)).should eq([HIGH])
      {"/logout", "/user-not-found", "/not-allowed", "/500", "/saml/problem", "/?sso=expired", "/?reason=bad_signature"}.each do |to|
        saml(store, response_xml, headers: "Location: #{to}\r\n#{cookie}").should be_empty, to
      end
      saml(store, response_xml, headers: "Location: /\r\n#{cookie}").map(&.[1]).should eq([MEDIUM])
    end
  end

  it "does not take an error page, another round or a second post for an accepted response" do
    with_store do |store|
      cookie = "Set-Cookie: PHPSESSID=8d1f0c2b7a6e5d4c3b2a\r\n"
      page = ->(body : String) do
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n#{cookie}\r\n", target: "/saml/acs", method: "POST", body: body,
          req_headers: "Content-Type: application/x-www-form-urlencoded\r\n", req_body: "SAMLResponse=#{URI.encode_www_form(Base64.strict_encode(response_xml))}")
        probe_check(Gori::Probe::Passive::SamlWeakAssertion.new, detail).map(&.severity)
      end
      page.call("<p>invalid_response</p><p>No Signature found. SAML Response rejected</p>").should be_empty
      page.call("<h1>Welcome</h1>").should be_empty
      page.call("<script>window.location.href='/home'</script>").should eq([HIGH])
      {"https://login.microsoftonline.com/0a1b/saml2?SAMLRequest=abc", "/unauthenticated", "/account/not-authorised"}.each do |to|
        saml(store, response_xml, headers: "Location: #{to}\r\n#{cookie}").should be_empty, to
      end
      saml(store, response_xml, status: 307, headers: "Location: https://sp.test/saml/acs\r\n").should be_empty
    end
  end

  it "sees the signature of the SimpleSign binding, and leaves a compressed form alone" do
    with_store do |store|
      form = "SAMLResponse=#{URI.encode_www_form(Base64.strict_encode(response_xml(signature + LIMITED).sub(signature, "")))}"
      check = ->(body : String, more : String) do
        detail = probe_capture_flow(store, "HTTP/1.1 302 Found\r\nLocation: /home\r\n\r\n", status: 302, content_type: nil, target: "/acs", method: "POST",
          req_headers: "Content-Type: application/x-www-form-urlencoded\r\n#{more}", req_body: body)
        probe_check(Gori::Probe::Passive::SamlWeakAssertion.new, detail).map(&.severity)
      end
      check.call(form, "").should eq([MEDIUM])
      check.call("#{form}&SigAlg=x&Signature=abcd1234&KeyInfo=x", "").should be_empty
      check.call(form, "Content-Encoding: gzip\r\n").should be_empty
    end
  end

  it "flags an unsigned response that signed somebody in" do
    with_store do |store|
      saml(store, response_xml).should eq([{"saml_unsigned_assertion", HIGH, "a session cookie was set"}])
      saml(store, response_xml, headers: "Location: /home\r\n").should eq([{"saml_unsigned_assertion", MEDIUM, "redirected on"}])
      saml(store, response_xml, headers: "Location: /home\r\nSet-Cookie: XSRF-TOKEN=8d1f0c2b7a6e5d4c3b2a\r\n").should eq([{"saml_unsigned_assertion", MEDIUM, "redirected on"}])
    end
  end

  it "says nothing of a response the application refused, or that signs either part" do
    with_store do |store|
      saml(store, response_xml, status: 403, headers: "").should be_empty
      saml(store, response_xml, status: 200, headers: "").should be_empty
      {"/login", "/saml/error", "https://sp.test/?message=invalid", "/auth/signin?x=1"}.each do |to|
        saml(store, response_xml, headers: "Location: #{to}\r\nSet-Cookie: PHPSESSID=8d1f0c2b7a6e5d4c3b2a\r\n").should be_empty, to
      end
      saml(store, response_xml(signature + LIMITED)).should be_empty
      saml(store, response_xml(LIMITED, signature)).should be_empty
      saml(store, response_xml(assertion: false)).should be_empty
      saml(store, response_xml(outside: "<saml:EncryptedAssertion/>")).should be_empty
      saml(store, "<notsaml/>").should be_empty
      saml(store, "<samlp:Response").should be_empty
    end
  end

  it "flags SHA-1 and missing limits" do
    with_store do |store|
      old = signature("http://www.w3.org/2000/09/xmldsig#rsa-sha1", "http://www.w3.org/2000/09/xmldsig#sha1")
      saml(store, response_xml(old + LIMITED)).should eq([{"saml_weak_assertion", LOW, "SHA-1 signature"}])
      saml(store, response_xml(signature)).should eq([{"saml_weak_assertion", LOW, "no Audience, no NotOnOrAfter"}])
      bearer = %(<saml:Subject><saml:SubjectConfirmation><saml:SubjectConfirmationData NotOnOrAfter="2026-12-30T00:05:00Z"/></saml:SubjectConfirmation></saml:Subject>)
      only_subject = response_xml(signature).sub(%(<saml:Subject><saml:NameID>ann@acme.test</saml:NameID></saml:Subject>), bearer)
      saml(store, only_subject).should eq([{"saml_weak_assertion", LOW, "no Audience"}])
    end
  end

  it "reads the redirect binding, whose signature is in the query, and leaves the query out of the finding" do
    with_store do |store|
      value = Gori::Saml.encode_value(response_xml, :redirect)
      check = ->(query : String) do
        detail = probe_capture_flow(store, "HTTP/1.1 302 Found\r\nLocation: /home\r\nSet-Cookie: sid=8d1f0c2b7a6e5d4c3b2a\r\n\r\n", status: 302,
          content_type: nil, target: "/acs?SAMLResponse=#{value}#{query}")
        probe_check(Gori::Probe::Passive::SamlWeakAssertion.new, detail)
      end
      det = check.call("").first
      det.code.should eq("saml_unsigned_assertion")
      det.url.should eq("https://acme.test/acs")
      check.call("&SigAlg=x&Signature=abc").should be_empty
    end
  end

  it "knows a sign-in page behind the #, and the end of a sign-in by its name" do
    with_store do |store|
      {"/app" => HIGH, "/app#/home" => HIGH, "/sso/complete" => HIGH, "/sso/success" => HIGH, "/app/#/login" => nil, "/#/login" => nil, "/#!/signin?next=a" => nil, "/sso/login" => nil, "/#/sso/callback" => Gori::Store::Severity::Medium, "/app/#/login/success" => HIGH}.each do |location, severity|
        saml(store, response_xml, headers: "Location: #{location}\r\nSet-Cookie: PHPSESSID=8d1f0c2b7a6e5d4c3b2a; HttpOnly\r\n").map(&.[1]).should eq([severity].compact), location
      end
    end
  end
end
