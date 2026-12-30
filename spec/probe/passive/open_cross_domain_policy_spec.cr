require "../../spec_helper"
require "../../support/probe_harness"

private def xdomain(store, body : String)
  probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: text/xml\r\n\r\n",
    content_type: "text/xml", body: body)
end

describe Gori::Probe::Passive::OpenCrossDomainPolicy do
  it "flags a wildcard Flash cross-domain policy" do
    with_store do |store|
      body = %(<?xml version="1.0"?><cross-domain-policy><allow-access-from domain="*"/></cross-domain-policy>)
      probe_codes_of(xdomain(store, body)).should contain("open_cross_domain_policy")
    end
  end

  it "flags a wildcard Silverlight client-access policy" do
    with_store do |store|
      body = %(<access-policy><cross-domain-access><policy><allow-from><domain uri="*"/></allow-from></policy></cross-domain-access></access-policy>)
      probe_codes_of(xdomain(store, body)).should contain("open_cross_domain_policy")
    end
  end

  # The sample HTML5 Boilerplate shipped: the live rule permits nothing.
  it "does not flag a grant inside a comment, but does flag one beside it" do
    with_store do |store|
      sample = %(<cross-domain-policy><site-control permitted-cross-domain-policies="none"/><!-- <allow-access-from domain="*" secure="false"/> --></cross-domain-policy>)
      probe_codes_of(xdomain(store, sample)).should_not contain("open_cross_domain_policy")
      live = %(<cross-domain-policy><!-- legacy --><allow-access-from domain="*"/></cross-domain-policy>)
      probe_codes_of(xdomain(store, live)).should contain("open_cross_domain_policy")
    end
  end

  it "does not flag a policy scoped to specific origins" do
    with_store do |store|
      body = %(<cross-domain-policy><allow-access-from domain="*.example.com"/><allow-access-from domain="cdn.trusted.test"/></cross-domain-policy>)
      probe_codes_of(xdomain(store, body)).should_not contain("open_cross_domain_policy")
    end
  end

  it "does not flag a page that merely mentions crossdomain in prose" do
    with_store do |store|
      probe_codes_of(probe_analyze_html(store,
        %(<p>We serve a crossdomain.xml with domain="*" for legacy clients — see docs.</p>)))
        .should_not contain("open_cross_domain_policy")
    end
  end

  it "wants the policy to be the whole answer, and reads Silverlight's address with a scheme" do
    with_store do |store|
      found = ->(target : String, type : String, body : String) { probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n\r\n", content_type: type, target: target, body: body).count(&.code.==("open_cross_domain_policy")) }
      flash = %(<cross-domain-policy><allow-access-from domain="*"/></cross-domain-policy>)
      silverlight = ->(uri : String) { %(<?xml version="1.0"?><access-policy><cross-domain-access><policy><allow-from><domain uri="#{uri}"/></allow-from></policy></cross-domain-access></access-policy>) }
      found.call("/crossdomain.xml", "text/xml", %(<?xml version="1.0"?>\n<!DOCTYPE cross-domain-policy SYSTEM "http://www.adobe.test/a.dtd">\n<!-- a -->\n#{flash})).should eq(1)
      found.call("/crossdomain.xml", "text/x-cross-domain-policy", flash).should eq(1)
      found.call("/crossdomain.xml", "text/xml", %(<?xml version="1.0"?><?xml-stylesheet href="a.xsl"?>\n<!DOCTYPE cross-domain-policy [ <!ELEMENT cross-domain-policy (allow-access-from*)> ]>\n#{flash})).should eq(1)
      found.call("/api/post", "application/json", {body: flash}.to_json).should eq(0)
      found.call("/a.js", "application/javascript", "var policy='#{flash}'").should eq(0)
      {"http://*" => 1, "*" => 1, "http://*.acme.test" => 0}.each { |uri, count| found.call("/clientaccesspolicy.xml", "text/xml", silverlight.call(uri)).should eq(count), uri }
    end
  end
end
