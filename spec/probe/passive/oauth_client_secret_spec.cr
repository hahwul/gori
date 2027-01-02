require "../../spec_helper"
require "../../support/probe_harness"

private BROWSER = "User-Agent: Mozilla/5.0\r\nOrigin: https://acme.test\r\n"

private def served(store, body : String, *, ct = "application/javascript", req_headers = "", method = "GET")
  detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: #{ct}\r\n\r\n", content_type: ct, body: body,
    req_headers: req_headers, method: method)
  probe_check(Gori::Probe::Passive::OAuthClientSecret.new, detail).map { |d| {d.severity, d.evidence} }
end

private def token_request(store, req_body : String, *, req_headers = BROWSER, status = 200)
  detail = probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nContent-Type: application/json\r\n\r\n", status: status,
    content_type: "application/json", body: %({"access_token":"x"}), method: "POST", target: "/oauth/token", req_headers: req_headers, req_body: req_body)
  probe_check(Gori::Probe::Passive::OAuthClientSecret.new, detail).map { |d| {d.severity, d.evidence} }
end

describe Gori::Probe::Passive::OAuthClientSecret do
  it "flags a client secret in a script, a page and a public settings file" do
    with_store do |store|
      medium = Gori::Store::Severity::Medium
      served(store, %(const c={clientId:"web",clientSecret:"#{PROBE_KEY_TAIL}"})).should eq([{medium, "client_secret in a script"}])
      served(store, %(<script>window.cfg={"client_secret":"#{PROBE_KEY_TAIL}"}</script>), ct: "text/html")
        .should eq([{medium, "client_secret in a page"}])
      served(store, %({"oauth":{"OAUTH_CLIENT_SECRET":"#{PROBE_KEY_TAIL}"}}), ct: "application/json")
        .should eq([{medium, "client_secret in a settings file"}])
    end
  end

  it "lets a developer see their own app's secret" do
    with_store do |store|
      signed_in = "Cookie: session=k3j9x7q2m5v8b1n4\r\n"
      body = %({"client_secret":"#{PROBE_KEY_TAIL}"})
      served(store, body, ct: "application/json", req_headers: signed_in).should be_empty
      served(store, body, ct: "application/json", method: "POST").should be_empty
      served(store, "<script>x=#{body}</script>", ct: "text/html", req_headers: signed_in)
        .should eq([{Gori::Store::Severity::Low, "client_secret in a page"}])
    end
  end

  it "leaves values made for the page, placeholders and code" do
    with_store do |store|
      [%(clientSecret:"pi_3Mtw_secret_YrKJUKribcBjcG8HVhfZluoGH"), %(clientSecret:"#{PROBE_JWT}"), %(client_secret:"ek_68af296e8e408191a1120ab6383263c2"),
       %(clientSecret:"your-client-secret-1234"), %(clientSecret:"${CLIENT_SECRET_1234}"), %(clientSecret:"xxxxxxxxxxxxxxxx1"),
       %(clientSecret:"Enter the client secret 1"), %(e.clientSecret=t.clientSecret), %(clientSecret:"#{"GOC" + "SPX-"}#{PROBE_KEY_TAIL}"),
       %(clientSecretExpiresAt:"2026-01-01T00:00:00Z")].each do |body|
        served(store, body).should be_empty, body
      end
    end
  end

  it "flags a token request whose secret the browser sent" do
    with_store do |store|
      form = "grant_type=authorization_code&code=abc&client_id=web&client_secret=#{PROBE_KEY_TAIL}"
      token_request(store, form)
        .should eq([{Gori::Store::Severity::Medium, "grant_type=authorization_code with the client secret in the body"}])
      token_request(store, %({"grant_type":"client_credentials","client_id":"web","client_secret":"#{PROBE_KEY_TAIL}"}))
        .should eq([{Gori::Store::Severity::High, "grant_type=client_credentials with the client secret in the body"}])
      basic = "Authorization: Basic #{Base64.strict_encode("web:#{PROBE_KEY_TAIL}")}\r\n"
      token_request(store, "grant_type=password&username=a&password=b", req_headers: BROWSER + basic)
        .should eq([{Gori::Store::Severity::Medium, "grant_type=password with the client secret in the Basic header"}])
    end
  end

  it "leaves a public client, a refused request and one no browser sent" do
    with_store do |store|
      form = "grant_type=authorization_code&code=abc&client_id=web&client_secret=#{PROBE_KEY_TAIL}"
      token_request(store, "grant_type=authorization_code&code=abc&client_id=web&code_verifier=x").should be_empty
      token_request(store, "grant_type=authorization_code&client_id=web&client_secret=").should be_empty
      token_request(store, form, status: 401).should be_empty
      token_request(store, form, req_headers: "User-Agent: okhttp/4.9\r\n").should be_empty
      basic = "Authorization: Basic #{Base64.strict_encode("web:")}\r\n"
      token_request(store, "grant_type=password&username=a&password=b", req_headers: BROWSER + basic).should be_empty
    end
  end

  it "flags the token request a script builds itself" do
    with_store do |store|
      [%(p.append("client_secret","#{PROBE_KEY_TAIL}")), %(body.set('client_secret', '#{PROBE_KEY_TAIL}')),
       %(body:"grant_type=client_credentials&client_id=web&client_secret=#{PROBE_KEY_TAIL}"),
       %("https://id.acme.test/token?client_secret=#{PROBE_KEY_TAIL}&x=1")].each { |body| served(store, body).size.should eq(1), body }
      # A guide prints the last two.
      served(store, %(<pre>curl -d "client_secret=#{PROBE_KEY_TAIL}"</pre>), ct: "text/html").should be_empty
    end
  end

  it "leaves labels, the values of the standards and another service's page value" do
    with_store do |store|
      {"settings.oauth2.secret.label", "oauth2-secret-input", "7Fjfp0ZBr1KtDRbnfVdmIw", "polar_c_#{PROBE_KEY_TAIL}"}.each do |value|
        served(store, %(clientSecret:"#{value}")).should be_empty, value
      end
      served(store, %(["clientId","clientSecret","oauth2RedirectUrl"])).should be_empty
    end
  end

  it "takes any secret the server accepted, and not the log-in of a staging site" do
    with_store do |store|
      token_request(store, "grant_type=client_credentials&client_id=web&client_secret=demo-1").size.should eq(1)
      staging = "Authorization: Basic #{Base64.strict_encode("staging:letmein")}\r\n"
      token_request(store, "grant_type=authorization_code&code=a&client_id=web&code_verifier=x", req_headers: BROWSER + staging).should be_empty
      token_request(store, "grant_type=refresh_token&refresh_token=a&client_id=web", req_headers: BROWSER + staging).should be_empty
      unset = "Authorization: Basic #{Base64.strict_encode("undefined:undefined")}\r\n"
      token_request(store, "grant_type=client_credentials", req_headers: BROWSER + unset).should be_empty
    end
  end

  it "leaves an API description, a command line in a guide and the names of fields" do
    with_store do |store|
      described = %({"openapi":"3.0.0","paths":{},"example":{"client_secret":"#{PROBE_KEY_TAIL}"}})
      served(store, described, ct: "application/json").should be_empty
      served(store, %(children:"curl -X POST /token -d 'client_id=a&client_secret=#{PROBE_KEY_TAIL}'")).should be_empty
      {"styles_secretField__3kX9z", "oauth2SecretLabelText", "ck_#{PROBE_KEY_TAIL}"}.each do |value|
        served(store, %({clientSecret:"#{value}"})).should be_empty, value
      end
    end
  end

  it "leaves the secret a developer typed into an API explorer" do
    with_store do |store|
      token_request(store, "grant_type=client_credentials&client_id=web&client_secret=#{PROBE_KEY_TAIL}",
        req_headers: BROWSER + "Referer: https://acme.test/swagger-ui/index.html\r\n").should be_empty
    end
  end

  it "reads the Basic secret of the client the body names, with PKCE or without" do
    with_store do |store|
      basic = "Authorization: Basic #{Base64.strict_encode("web:#{PROBE_KEY_TAIL}")}\r\n"
      token_request(store, "grant_type=authorization_code&code=a&client_id=web&code_verifier=x", req_headers: BROWSER + basic).size.should eq(1)
      token_request(store, "grant_type=authorization_code&code=a&code_verifier=x", req_headers: BROWSER + basic).should be_empty
    end
  end

  it "reads the JSON of an attribute and of a string with escaped quotes" do
    with_store do |store|
      found = [{Gori::Store::Severity::Medium, "client_secret in a page"}]
      json = %({&quot;clientSecret&quot;:&quot;#{PROBE_KEY_TAIL}&quot;,&quot;region&quot;:&quot;eu&quot;})
      served(store, %(<div id="app" data-config="#{json}"></div>), ct: "text/html").should eq(found)
      served(store, %(<button data-clipboard-text="#{json}">Copy</button>), ct: "text/html").should be_empty
      served(store, %(<div data-text="Send #{json}"></div>), ct: "text/html").should be_empty
      escaped = %({"clientSecret":"#{PROBE_KEY_TAIL}"}).gsub('"', "\\u0022")
      served(store, "<script>var a=JSON.parse('#{escaped}')</script>", ct: "text/html").should eq(found)
    end
  end

  it "reads JSON that a page is labelled for, and a page behind stray output" do
    with_store do |store|
      json = %({"clientId":"web","clientSecret":"#{PROBE_KEY_TAIL}"})
      signed_in = "Cookie: session=k3j9x7q2m5v8b1n4\r\n"
      [json, "[]<!DOCTYPE html><html><script>var o=#{json}</script></html>"].each do |body|
        probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n", content_type: "text/html", body: body, req_headers: signed_in)
          .select(&.code.==("oauth_client_secret")).map(&.severity.label).should eq(["low"])
      end
    end
  end

  it "leaves the sample of a guide, and reads what stands behind one" do
    with_store do |store|
      sample = "clientSecret: 'df14af28c1875fbaf1d84fa7c3df300e3fe1570c'"
      {
        {"text/html", %(<pre><code class="language-js">const c = new OAuth2Client({ #{sample} });</code></pre>)},
        {"application/javascript", %((0,r.jsx)(n.code,{className:"language-js",children:"const c = new OAuth2Client({ #{sample} });"}))},
        {"text/html", %(<script id="__NEXT_DATA__" type="application/json">{"md":"```json\\n{\\"client_secret\\": \\"df14af28c1875fbaf1d84fa7c3df300e3fe1570c\\"}\\n```"}</script>)},
      }.each { |(type, body)| served(store, body, ct: type).should be_empty, body }
      [%(<code>npm i</code><script>var o={#{sample}}</script>), %(<pre><code>npm i<script>var o={#{sample}}</script>)]
        .each { |body| served(store, body, ct: "text/html").size.should eq(1), body }
      served(store, "e.exports=JSON.parse('{\"clientSecret\":\"df14af28c1875fbaf1d84fa7c3df300e3fe1570c\"}')").size.should eq(1)
    end
  end

  it "takes the menu of a site's languages for no code" do
    with_store do |store|
      secret = %(clientSecret:"df14af28c1875fbaf1d84fa7c3df300e3fe1570c")
      [%(e.className="language-select";var c={#{secret}};), %(t("language-switcher"),r.o={#{secret}};), %(e="language-fr";c={#{secret}};)].each { |code| served(store, code).size.should eq(1), code }
      served(store, %(e(n.code,{className:"language-bash",children:"#{secret.gsub('"', "'")}"}))).should be_empty
    end
  end

  it "leaves the key of Unleash's front-end proxy" do
    with_store do |store|
      secret = %("clientSecret":"1b2c3d4e-5f60-4718-92a3-b4c5d6e7f809")
      served(store, %(window.env={"unleash":{"proxy":"https://flag.acme.test/proxy",#{secret}}})).should be_empty
      served(store, %(window.env={"unleash":{"proxy":"https://flag.acme.test/proxy"},"oauth":{#{secret}}})).size.should eq(1)
    end
  end
end
