require "../../spec_helper"
require "../../support/probe_harness"

# `n` letters and digits with no run in them, as a real token has.
private def token(n : Int32) : String
  ("k7Qx2Rv9Tz4Wm" * (n // 13 + 1))[0, n]
end

describe Gori::Probe::Passive::Secrets do
  it "recognizes classic and routable GitLab tokens and both pipeline trigger lengths" do
    with_store do |store|
      {
        {"glpat-" + token(20), "GitLab token"},
        {"glpat-" + token(19) + "-", "GitLab token"},
        {"glpat-" + token(27) + ".0r03gxo7s", "GitLab token"},
        {"acme-glpat-" + token(300) + ".01.0r03gxo7s", "GitLab token"},
        {"glptt-" + token(19) + "-", "GitLab pipeline trigger token"},
        {"glptt-" + token(40), "GitLab pipeline trigger token"},
      }.each do |token, label|
        findings = probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n",
          content_type: "application/json", body: %({"credential":"#{token}"}))
        findings.select(&.code.==("secret_in_body")).map(&.evidence).should eq([label])
      end
    end
  end

  it "rejects near misses at the GitLab token boundaries" do
    [
      "glpat-" + token(20) + "-",
      "glpat-" + token(26) + ".0r03gxo7s",
      "glpat-" + token(301) + ".01.0r03gxo7s",
      "glpat-" + token(27) + ".01.0r03gxo7ss",
      "glpat-" + token(27) + ".1.0r03gxo7s",
      "glptt-" + token(19),
      "glptt-" + token(20) + "-",
      "glptt-" + token(40) + "_",
      "pre_glptt-" + token(40),
    ].each do |text|
      Gori::Probe::Passive::Secrets.patterns.none? { |pattern, _| pattern.matches?(text) }.should be_true
    end
  end

  # Split so secret-scanning push protection lets the fixtures by.
  aws_id = "AKIA" + "3ZQF7XKPL2WVNB6D"
  high = ->(text : String) { Gori::Probe::Passive::Secrets.patterns.select { |pattern, _| pattern.matches?(text) }.map(&.[1]) }

  it "does not read a signature that names its AWS key as a leaked key" do
    {
      "https://b.s3.amazonaws.com/a.png?X-Amz-Credential=#{aws_id}%2F20260101%2Fus-east-1%2Fs3%2Faws4_request&X-Amz-Signature=ab",
      %(<input name="x-amz-credential" value="#{aws_id}/20260101/us-east-1/s3/aws4_request">),
      %(<input name="x-amz-credential" value="#{aws_id}&#x2F;20260101&#x2F;us-east-1&#x2F;s3&#x2F;aws4_request">),
      %({"x-amz-credential":"#{aws_id}\\/20260101\\/us-east-1\\/s3\\/aws4_request"}),
      "https://b.s3.amazonaws.com/a.png?AWSAccessKeyId=#{aws_id}&Expires=1&Signature=ab",
      "https://b.s3.amazonaws.com/a.png?Expires=1&amp;AWSAccessKeyId=#{aws_id}",
      %("https://b.s3.amazonaws.com/a.png?Expires=1\\u0026AWSAccessKeyId=#{aws_id}"),
    }.each { |text| high.call(text).should be_empty, text }
    {
      "aws_access_key_id = #{aws_id}",
      %({"AccessKeyId":"#{aws_id}","SecretAccessKey":"x"}),
      "AWSAccessKeyId=#{aws_id}\nAWSSecretKey=x", # the downloaded rootkey.csv
      "#{aws_id}/2026",
    }.each { |text| high.call(text).should eq(["AWS access key id"]), text }
  end

  it "wants key material after a private-key header, however the page breaks the line" do
    line = "MIIEvQIBADANBgkqhkiG9w0BAQEFAASC" * 2
    {
      "-----BEGIN PRIVATE KEY-----\n#{line}\n",
      "-----BEGIN RSA PRIVATE KEY-----\r\n#{line}\r\n",
      %({"private_key":"-----BEGIN PRIVATE KEY-----\\n#{line}\\n"}),
      %({"private_key":"-----BEGIN PRIVATE KEY-----\\nMIIEvQ\\/#{line}\\n"}),
      "-----BEGIN RSA PRIVATE KEY-----\nProc-Type: 4,ENCRYPTED\nDEK-Info: AES-128-CBC,00AA\n\n#{line}\n",
      %(var k = "-----BEGIN EC PRIVATE KEY-----\\n" +\n  "#{line}\\n";),
      "-----BEGIN OPENSSH PRIVATE KEY-----<br>#{line}<br>",
      "-----BEGIN PRIVATE KEY-----&#10;#{line}&#10;",
      "-----BEGIN PRIVATE KEY----- #{line} -----END PRIVATE KEY-----",
    }.each { |text| high.call(text).should eq(["private key block"]), text }
    {
      %(key.replace("-----BEGIN PRIVATE KEY-----", "").replace("-----END PRIVATE KEY-----", "")),
      "const pem = `-----BEGIN PRIVATE KEY-----\n${body}\n-----END PRIVATE KEY-----`",
      "-----BEGIN PRIVATE KEY-----\n...\n-----END PRIVATE KEY-----",
      "-----BEGIN RSA PRIVATE KEY-----\nYOUR_PRIVATE_KEY_HERE\n-----END RSA PRIVATE KEY-----",
    }.each { |text| high.call(text).should be_empty, text }
  end

  it "gives up on a private-key header followed by a long run of separators" do
    started = Time.instant
    high.call("-----BEGIN PRIVATE KEY-----" + " \n" * 20_000).should be_empty
    high.call("-----BEGIN PRIVATE KEY-----\n" + "Ab-Cd: x\n" * 5_000).should be_empty
    high.call("-----BEGIN PRIVATE KEY-----\nAbc: " * 7_000).should be_empty
    (Time.instant - started).should be < 1.second
  end

  it "reports a Google API key as its own Low note, in a body and in a WebSocket message" do
    key = "AIza" + "SyA-1234567890abcdefghijklmnopqrstu"
    with_store do |store|
      found = probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n",
        content_type: "text/html", body: %(<script src="https://maps.googleapis.com/maps/api/js?key=#{key}"></script>))
      found.count(&.code.==("secret_in_body")).should eq(0)
      hit = found.find!(&.code.==("google_api_key_in_body"))
      hit.severity.should eq(Gori::Store::Severity::Low)
      hit.evidence.should be_nil # never the key itself
      detail = probe_capture_flow(store, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n",
        status: 101, content_type: nil, req_headers: "Upgrade: websocket\r\nConnection: Upgrade\r\n")
      ws = {1_i64, 2_i64}.map { |id| Gori::Store::WsMessage.new(id, detail.row.id, nil, id, "in", 1, key.to_slice) }.to_a
      codes = Gori::Probe::Passive.analyze(detail, ws).select(&.code.in?("secret_in_ws", "google_api_key_in_ws"))
      codes.map { |d| {d.code, d.severity} }.should eq([{"google_api_key_in_ws", Gori::Store::Severity::Low}])
    end
  end

  it "reports the GitLab credential type in WebSocket payloads" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n",
        target: "/ws", status: 101, content_type: nil, req_headers: "Upgrade: websocket\r\nConnection: Upgrade\r\n")
      payload = "glptt-" + token(40)
      messages = [Gori::Store::WsMessage.new(1_i64, detail.row.id, nil, 1_i64, "in", 1, payload.to_slice)]
      findings = Gori::Probe::Passive.analyze(detail, messages)
      findings.select(&.code.==("secret_in_ws")).map(&.evidence).should eq(["GitLab pipeline trigger token"])
    end
  end

  it "recognizes the current provider key prefixes and every spelling of a connection string" do
    with_store do |store|
      hits = ->(value : String) do
        probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n",
          content_type: "application/json", body: %({"v":"#{value}"})).select(&.code.==("secret_in_body")).map(&.evidence)
      end
      {
        "sk-svcacct-#{"a1" * 30}"                                           => "OpenAI API key",
        "sk-admin-#{"a1" * 30}"                                             => "OpenAI API key",
        "sk-#{"a1" * 10}T3BlbkFJ#{"b2" * 10}"                               => "OpenAI API key",
        "sk-ant-oat01-#{"a1" * 30}"                                         => "Anthropic API key",
        "https:\\/\\/hooks.slack.com\\/services\\/T00\\/B00\\/#{"x1" * 10}" => "Slack webhook url",
        "redis://:N0tARealOne@cache.internal:6379/0"                        => "database URI with inline credentials",
        "postgresql+psycopg2://app:N0tARealOne@db.internal/x"               => "database URI with inline credentials",
        "postgres:\\/\\/app:N0tARealOne@db.internal\\/x"                    => "database URI with inline credentials",
      }.each { |value, label| hits.call(value).should eq([label]), value }
      {"redis://:password@redis", "redis://:changeme@cache.internal", "postgresql+asyncpg://u:$DB_PASS@db.internal",
       "redis://localhost:6379/0", "sk-admin-panel", "sk-#{"a1" * 24}"}.each { |value| hits.call(value).should be_empty, value }
    end
  end

  it "recognizes the vendor keys that have a prefix and a shape of their own" do
    hits = ->(value : String) do
      Gori::Probe::Passive::Secrets.patterns.select { |pat, _, gate| Gori::Probe::Passive::Secrets.leaked?(pat, gate, value) }.map(&.[1])
    end
    {
      "ghr_#{"a1" * 38}"                                          => "GitHub token",
      "hvs.#{"a1" * 48}"                                          => "HashiCorp Vault token",
      "glsa_#{"a1" * 16}_#{"a1" * 4}"                             => "Grafana service account token",
      "dckr_pat_#{"a1" * 14}"                                     => "Docker Hub token",
      "ATATT3xFfGF0#{"a1" * 40}"                                  => "Atlassian API token",
      "sb_secret_#{"a1" * 12}"                                    => "Supabase secret key",
      "sbp_#{"a1" * 20}"                                          => "Supabase access token",
      "gsk_#{"a1" * 26}"                                          => "Groq API key",
      "sk-or-v1-#{"a1" * 32}"                                     => "OpenRouter API key",
      "xai-#{"a1" * 40}"                                          => "xAI API key",
      "xkeysib-#{"a1" * 32}-#{"a1" * 8}"                          => "Brevo API key",
      "https://discord.com/api/webhooks/#{"12" * 9}/#{"a1" * 34}" => "Discord webhook url",
      "Endpoint=sb://a.test/;SharedAccessKey=#{"a1" * 21}a="      => "Azure Service Bus key",
    }.each { |value, label| hits.call(value).should eq([label]), value }
  end

  it "recognizes GitLab's machine tokens and the keys AI and monitoring services issue" do
    hits = ->(value : String) do
      Gori::Probe::Passive::Secrets.patterns.select { |pat, _, gate| Gori::Probe::Passive::Secrets.leaked?(pat, gate, value) }.map(&.[1])
    end
    gitlab = "GitLab runner, deploy, agent, SCIM or app token"
    {
      "glrt-#{"a1" * 10}"                                  => gitlab,
      "glrt-t1_#{"a1" * 10}"                               => gitlab,
      "glrt-#{"a1" * 23}.01.#{"a1" * 4}a"                  => gitlab,
      "glrt-t3_#{"a1" * 20}.#{"a1" * 4}a"                  => gitlab,
      "glrtr-#{"a1" * 10}"                                 => gitlab,
      "glrct-#{"a1" * 10}"                                 => gitlab,
      "gldt-#{"a1" * 10}"                                  => gitlab,
      "acme-gldt-#{"a1" * 20}.01.#{"a1" * 4}a"             => gitlab,
      "glsoat-#{"a1" * 10}"                                => gitlab,
      "glagent-#{"a1" * 25}"                               => gitlab,
      "glagent-#{"a1" * 30}.01.#{"a1" * 4}a"               => gitlab,
      "gloas-#{"a1" * 32}"                                 => gitlab,
      "AQ.Ab8RN6#{"a1" * 22}"                              => "Google Gemini API key",
      "https://a.test/v1beta/models?key=AQ.Ab#{"_-" * 24}" => "Google Gemini API key",
      "nvapi-#{"a1" * 31}-_"                               => "NVIDIA API key",
      "pcsk_a1B2c_#{"a1" * 31}b"                           => "Pinecone API key",
      "pcsk_a1B2c3_#{"a1" * 31}b"                          => "Pinecone API key",
      "lsv2_pt_#{"a1" * 16}_#{"b2" * 5}"                   => "LangSmith API key",
      "lsv2_sk_#{"a1" * 16}_#{"b2" * 5}"                   => "LangSmith API key",
      "sntryu_#{"a1" * 32}"                                => "Sentry auth token",
      "sntryi_#{"a1" * 32}"                                => "Sentry auth token",
      "sntrys_eyJpYXQiOjE3#{"a1" * 60}==_#{"b/" * 21}b"    => "Sentry auth token",
      # As PHP's JSON writes it.
      "sntrys_eyJpYXQiOjE3#{"a1" * 60}_#{"b\\/" * 21}b" => "Sentry auth token",
    }.each { |value, label| hits.call(value).should eq([label]), value }
  end

  it "knows the keys that carry a mark of their vendor's own" do
    hits = ->(value : String) do
      Gori::Probe::Passive::Secrets.patterns.select { |pat, _, gate| Gori::Probe::Passive::Secrets.leaked?(pat, gate, value) }.map(&.[1])
    end
    uuid = "a1b2c3d4-a1b2-c3d4-a1b2-#{"a1" * 6}"
    {
      "#{"a1" * 26}JQQJ99#{"B2" * 13}"                                                                 => "Azure API key",
      "#{"a1" * 22}AzFu#{"b2" * 2}cQ=="                                                                => "Azure Functions key",
      "key: #{"a1" * 38}+ASt#{"b2" * 2}cQ=="                                                           => "Azure Storage account key",
      "a1B8Q~#{"a1" * 17}"                                                                             => "Microsoft Entra client secret",
      "ABSK#{"a1" * 64}="                                                                              => "Amazon Bedrock API key",
      "v1.0-#{"a1" * 12}-#{"b2" * 73}"                                                                 => "Cloudflare origin CA key",
      "cfut_#{"Zk1" * 13}Q#{"a1" * 4}"                                                                 => "Cloudflare API token",
      "tskey-auth-#{"k1" * 6}CNTRL-#{"b2" * 16}"                                                       => "Tailscale key",
      "FlyV1 fm2_#{"lJ1" * 40}"                                                                        => "Fly.io access token",
      "dp.pt.#{"a1" * 21}b"                                                                            => "Doppler token",
      "dp.st.prd.#{"a1" * 21}b"                                                                        => "Doppler token",
      "ops_eyJ#{"a1" * 130}"                                                                           => "1Password service account token",
      "AGE-SECRET-KEY-1#{"QP" * 29}"                                                                   => "age secret key",
      "pscale_tkn_#{"a1" * 21}b"                                                                       => "PlanetScale token",
      "pscale_pw_#{"a1" * 21}b"                                                                        => "PlanetScale token",
      "mdb_sa_sk_#{"a1" * 20}"                                                                         => "MongoDB Atlas service account secret",
      "glc_eyJ#{"a1" * 40}"                                                                            => "Grafana Cloud token",
      "dt0c01.#{"A1" * 12}.#{"B2" * 32}"                                                               => "Dynatrace token",
      "bkua_#{"a1" * 20}"                                                                              => "Buildkite token",
      "CCIPAT_#{"a1" * 11}_#{"b2" * 20}"                                                               => "CircleCI token",
      "pul-#{"a1" * 20}"                                                                               => "Pulumi access token",
      "rubygems_#{"a1" * 24}"                                                                          => "RubyGems API key",
      "AKCp#{"a1" * 34}b"                                                                              => "JFrog API key",
      "squ_#{"a1" * 20}"                                                                               => "SonarQube token",
      "figd_#{"a1" * 20}"                                                                              => "Figma token",
      "CFPAT-#{"a1" * 21}b"                                                                            => "Contentful management token",
      "vercel_blob_rw_#{"a1" * 8}_#{"b2" * 15}"                                                        => "Vercel Blob token",
      "pplx-#{"a1" * 24}"                                                                              => "Perplexity API key",
      "tvly-dev-#{"a1" * 16}"                                                                          => "Tavily API key",
      "e2b_#{"a1" * 20}"                                                                               => "E2B API key",
      "napi_#{"a1" * 32}"                                                                              => "Neon API key",
      "nfp_#{"a1" * 18}"                                                                               => "Netlify token",
      "EZAK#{"a1" * 27}"                                                                               => "EasyPost API key",
      "FLWSECK-#{"a1" * 16}-X"                                                                         => "Flutterwave secret key",
      "secret_#{"a1" * 21}b"                                                                           => "Notion token",
      "sk-lf-#{uuid}"                                                                                  => "Langfuse secret key",
      "sk_#{"a1" * 24}"                                                                                => "ElevenLabs API key",
      "phx_#{"a1" * 22}"                                                                               => "PostHog personal API key",
      "access_token$production$#{"a1" * 8}$#{"b2" * 16}"                                               => "Braintree access token",
      "#{"a1" * 16}-us14"                                                                              => "Mailchimp API key",
      "hvb.#{"a1" * 70}"                                                                               => "HashiCorp Vault token",
      "https://acme.webhook.office.com/webhookb2/#{uuid}@#{uuid}/IncomingWebhook/#{"a1" * 16}/#{uuid}" => "Microsoft Teams webhook url",
      "jdbc:postgresql://db1.acme.test:5432/app?user=app&password=#{PROBE_KEY_TAIL[0, 14]}"            => "database URI with inline credentials",
      "jdbc:sqlserver://db1:1433;databaseName=app;user=sa;password=#{PROBE_KEY_TAIL[0, 14]};"          => "database URI with inline credentials",
    }.each { |value, label| hits.call(value).should eq([label]), value }
    ["#{"a1" * 26}JQQJ99#{"B2" * 12}", "#{"a1" * 60}JQQJ99#{"B2" * 13}", "#{"a1" * 60}+ASt#{"b2" * 40}", "#{"a1" * 60}AzFu#{"b2" * 2}cQ==",
     "a1B8Q~short", "v1.0-#{"a1" * 12}-#{"b2" * 40}", "cfut_#{"a1" * 10}", "tskey-auth-your-key-here", "dp.pt.#{"x" * 43}", "phc_#{"a1" * 22}",
     "pk-lf-#{uuid}", "pul-#{"a1" * 21}", "#{"a1" * 16}-us-east-1", "#{"a1" * 20}-us14", "sk_#{"a1" * 32}", "pplx-7b-online", "napi_create_reference_and_more", "pi_3Mt_secret_#{"a1" * 21}b", "FLWSECK_TEST-#{"a1" * 16}-X",
     "/img/#{"a1" * 16}-us1.png", "/i18n/#{"a1" * 16}-us1", "#{"0" * 32}-us1", "#{"0123456789abcdef" * 2}-us6",
     "jdbc:postgresql://db1:5432/app?user=app&password=[password]", "jdbc:postgresql://db1:5432/app?user=app&password=Password123",
     "jdbc:postgresql://db1:5432/app?user=app&password=password", "jdbc:postgresql://db1:5432/app?user=app&password=${DB_PASSWORD}",
     "jdbc:postgresql://localhost:5432/app?user=app&password=#{PROBE_KEY_TAIL[0, 14]}", "jdbc:postgresql://db1:5432/app?ssl=true",
     # A README's compose file, its words and its hosts.
     "jdbc:postgresql://postgres:5432/keycloak?user=keycloak&amp;password=keycloak", "jdbc:postgresql://db:5432/app?user=app&password=mysecretpassword",
     "jdbc:mysql://host:3306/db?user=foo&password=foobar1", "jdbc:mysql://db.example.com:3306/app?user=app&password=Hunter2024x",
     "jdbc:mysql://your-db.acme.test/app?user=app&password=Hunter2024x", "jdbc:mysql://db.acme.test/app?user=app&password=:dbPassword",
     "postgres://app:mysecretpassword1@db/app"].each { |value| hits.call(value).should be_empty, value }
    # On a real host a weak one counts, whatever it opens on.
    ["Admin2024", "Corp12345678", ".Qm7vT2xLp9", "[Qm7vT2x"].each do |password|
      value = "jdbc:postgresql://db1.acme.test:5432/app?user=app&password=#{password}"
      hits.call(value).should eq(["database URI with inline credentials"]), value
    end
  end

  # A longer or shorter run of the same characters is something else, and so are the tokens and ids
  # that GitLab and Sentry put in their own clients' pages, the CSS classes and the docs' examples.
  it "does not take what only begins like one of those for a key" do
    hits = ->(value : String) do
      Gori::Probe::Passive::Secrets.patterns.select { |pat, _, gate| Gori::Probe::Passive::Secrets.leaked?(pat, gate, value) }.map(&.[1])
    end
    ["glrt-#{"a1" * 9}", "glrt-#{"a1" * 11}", "glrt-table-header-wrapper", "gldt-list-item-content-ab", "glagent-#{"ab-c" * 12}de",
     "glrt-#{"x" * 20}", "gldt-your-deploy-token-12", "xglrt-#{"a1" * 10}", "glft-#{"a1" * 10}", "glimt-#{"a1" * 12}a",
     "glffct-#{"a1" * 10}", "AQ.Ab#{"a1" * 23}", "AQ.Ab#{"a1" * 25}", "AQ.Ab#{"x" * 48}", "eAQ.Ab#{"a1" * 24}",
     "AQxAb#{"a1" * 24}", "nvapi-#{"a1" * 31}", "nvapi-#{"x" * 64}", "nvapi-your-api-key-here", "pcsk_#{"a1" * 34}b",
     "pcsk_a1B2c_#{"a1" * 30}b", "lsv2_pt_#{"a1" * 16}", "lsv2_tr_#{"a1" * 16}_#{"b2" * 5}", "lsv2_pt_#{"x" * 32}_#{"x" * 10}",
     "sntryu_#{"a1" * 31}", "sntrys_eyJ#{"a1" * 60}", "https://#{"a1" * 16}@o1234.ingest.sentry.io/42"].each { |value| hits.call(value).should be_empty, value }
  end

  it "reports a Gemini key in a page as High, unlike the public Google key beside it" do
    with_store do |store|
      found = probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/javascript\r\n\r\n",
        content_type: "application/javascript", body: %(init({ai:"AQ.Ab#{"a1" * 24}",maps:"AIza#{"a1" * 17}b"});))
        .select(&.code.in?("secret_in_body", "google_api_key_in_body")).map { |d| {d.code, d.severity, d.evidence} }
      found.should eq([{"secret_in_body", Gori::Store::Severity::High, "Google Gemini API key"},
                       {"google_api_key_in_body", Gori::Store::Severity::Low, nil}])
    end
  end

  # The format with its random part written as a run, as docs and input hints print it.
  it "does not read a vendor's placeholder as a key" do
    hits = ->(value : String) do
      Gori::Probe::Passive::Secrets.patterns.select { |pat, _, gate| Gori::Probe::Passive::Secrets.leaked?(pat, gate, value) }.map(&.[1])
    end
    ["AKIA#{"X" * 16}", "ghp_#{"x" * 36}", "npm_#{"x" * 36}", "sk_live_#{"x" * 24}", "hf_#{"x" * 34}",
     "https://hooks.slack.com/services/T00000000/B00000000/#{"X" * 24}"].each { |value| hits.call(value).should be_empty, value }
    # One beside a real key does not hide it.
    hits.call("ghp_#{"x" * 36} ghp_#{"a1" * 18}").should eq(["GitHub token"])
  end

  it "does not read a slot for a database password as one" do
    hits = ->(value : String) do
      Gori::Probe::Passive::Secrets.patterns.select { |pat, _, gate| Gori::Probe::Passive::Secrets.leaked?(pat, gate, value) }.map(&.[1])
    end
    ["mongodb+srv://&lt;username&gt;:&lt;password&gt;@cluster0.ab1cd.mongodb.net", "postgres://postgres:[YOUR-PASSWORD]@db.x.supabase.co",
     "postgres://app:$(DB_PASSWORD)@db.internal", "postgres://app:{password}@db.internal", "mysql://root:mypassword@db.internal",
     "mysql://app:your_password@db.internal", "redis://u:N0tARealOne@redis2.example.com", "postgres://app:••••••••@db.internal",
     "postgres://postgres:postgres@db:5432/app", "mysql://root:rootpassword@db/app",
     # JDBC: a port and properties, no credentials before an `@`.
     "jdbc:sqlserver://acme.database.windows.net:1433;database=shop;user=admin@acme;encrypt=true"].each { |value| hits.call(value).should be_empty, value }
    # The same guessable pair on a real host is a disclosure.
    ["postgres://postgres:postgres@db.acme.test/app", "postgres://postgres:postgres@10.0.0.5", "mysql://app:pass-N0tReal@db",
     "mysql://root:rootpassword@10.20.0.5:3306/app", "mssql://sa:S3cretPw99@db.acme.test/shop"].each do |value|
      hits.call(value).should eq(["database URI with inline credentials"]), value
    end
  end

  it "reads an Azure storage key through a JSON writer's escapes" do
    key = "lNZJPJ1cNGC+MSAeaf7aoO7ouZl/XHwpmf2v5ZMlPNZUr0361xQnoK6z/ukjL4ryIR+e5JHFsQvstVY7/B5vkw"
    entry = Gori::Probe::Passive::Secrets.patterns.find!(&.[1].==("Azure Storage account key"))
    ["AccountKey=#{key}==", "AccountKey=#{key.gsub("+", "\\u002B")}==", "AccountKey\\u003d#{key}\\u003d\\u003d", "AccountKey=#{key.gsub("/", "\\/")}=="].each do |text|
      entry[0].matches?(text).should be_true, text
    end
  end

  # What a vendor publishes, and what a signature names, is in many pages and opens nothing.
  it "passes over an upload form's key id, a published key and a slot for a password" do
    id = PROBE_AWS_KEY_ID
    policy = %("x-amz-security-token":"#{"T0" * 400}","policy":"eyJleHA","signature":"a=")
    azurite = "Eby8vdM02xNOcqFlqUwJPLlmEtlCDXJ1OUzFT50uSRZ6IFsuFq2UVErCz4I6tq/" + "K1SZFPTOtr/KBHBeksoGMGw=="
    silent = [
      %({"url":"https://b.s3.amazonaws.com/","fields":{"key":"a","AWSAccessKeyId":"#{id}",#{policy}}}),
      %(<input type="hidden" name="AWSAccessKeyId" value="#{id}"><input type="hidden" name="policy" value="eyJleHA">),
      "<Error><Code>SignatureDoesNotMatch</Code><AWSAccessKeyId>#{id}</AWSAccessKeyId><StringToSign>AWS4</StringToSign></Error>",
      "AKIA" + "111111111EXAMPLE", "ghp" + "_16C7e42F292c6912E7710c838347Ae178B4a",
      "AccountName=devstoreaccount1;AccountKey=#{azurite}",
      "postgres://user:\#{password}@host/db", "postgres://user:%PASSWORD%@host/db", "postgres://user:$db_password@host/db",
      "postgres://postgres:mysecretpassword@db:5432/app", "postgres://user:YourStrongPassword@host/db",
      "mongodb+srv://myDatabaseUser:D1fficultP%40ssw0rd@cluster0.example.mongodb.net/?w=majority",
    ]
    fires = [
      %({"AWSAccessKeyId":"#{id}","AWSSecretAccessKey":"abc","policy":"admin"}), "postgres://app:$ecretWord@db.acme.com/x",
      %({"AWSAccessKeyId":"#{id}","AWSSecretKey":"abc"}), %({"AccessKeyId":"#{id}","SecretAccessKey":"x"}),
      %({"creds":{"AWSAccessKeyId":"#{id}","AWSSecretKey":"abc"},"x":{"policy":"a"}}),
      "<c><AWSAccessKeyId>#{id}</AWSAccessKeyId><AWS_SECRET>x</AWS_SECRET></c>", "<c><AWSSecretKey>x</AWSSecretKey><AWSAccessKeyId>#{id}</AWSAccessKeyId></c>",
      "AccountName=shop;AccountKey=#{"b7" * 43}==", "ghp" + "_#{"a1" * 18}",
      "postgres://svc:YourStrongPassword@db.acme.test/app", "postgres://app:kX9fj2Lq0aPz@db:5432/app",
      "mysql://app:secretsauce77@db",
    ]
    matched = ->(text : String) { Gori::Probe::Passive::Secrets.patterns.any? { |pattern, _, gate| Gori::Probe::Passive::Secrets.leaked?(pattern, gate, text) } }
    silent.each { |text| {text, matched.call(text)}.should eq({text, false}) }
    fires.each { |text| {text, matched.call(text)}.should eq({text, true}) }
  end

  it "recognizes each vendor's token at its own length, alone and inside a URL" do
    label = ->(text : String) { Gori::Probe::Passive::Secrets.patterns.select { |pattern, _, gate| Gori::Probe::Passive::Secrets.leaked?(pattern, gate, text) }.map(&.[1]) }
    alnum, hex = "a1B2c3D4", "0a1b2c3d"
    telegram = ":AA" + alnum * 4 + "x"
    {
      "https://api.telegram.org/bot4802173659#{telegram}/sendMessage"            => "Telegram bot token",
      "4802173659#{telegram}"                                                    => "Telegram bot token",
      "https://hooks.slack.com/workflows/T0ABC/A0ABC/480217365/#{alnum * 3}"     => "Slack webhook url",
      "https://hooks.slack.com/triggers/T0ABC/480217365/#{hex * 4}"              => "Slack webhook url",
      "https://discord.com/api/v10/webhooks/480217365902718364/#{alnum * 8}abcd" => "Discord webhook url",
      "hvs.#{alnum * 3}"                                                         => "HashiCorp Vault token",
      "#{alnum}a1B2c3.atlasv1.#{alnum * 8}abc"                                   => "Terraform Cloud token",
      "pat#{alnum}a1B2c3.#{hex * 8}"                                             => "Airtable access token",
      "pat-na1-#{hex}-1234-1234-1234-#{hex}0a1b"                                 => "HubSpot access token",
      "ntn_48021736590#{alnum * 4}abc"                                           => "Notion token",
      "lin_api_#{alnum * 5}"                                                     => "Linear API key",
      "NRAK-#{"A1B2C3D4E" * 3}"                                                  => "New Relic user key",
      "PMAK-#{hex * 3}-#{hex * 4}0a"                                             => "Postman API key",
      "whsec_#{alnum * 4}"                                                       => "Stripe webhook secret",
      "npm_#{alnum * 4}abcd"                                                     => "npm access token",
      "glsa_#{alnum * 4}_#{hex}"                                                 => "Grafana service account token",
      "dop_v1_#{hex * 8}"                                                        => "DigitalOcean token",
    }.each do |text, name|
      {text, label.call(text)}.should eq({text, [name]})
      {text, label.call("x#{text}")}.should eq({text, [] of String}) unless text.starts_with?("https")
    end
    ["x4802173659#{telegram}", "48021736590#{telegram}", "x.atlasv1.#{alnum * 8}abc", "hvs.#{"abcdefgh" * 3}"]
      .each { |text| {text, label.call(text)}.should eq({text, [] of String}) }
  end

  it "passes over a key that documentation made up" do
    matched = ->(text : String) { Gori::Probe::Passive::Secrets.patterns.any? { |pattern, _, gate| Gori::Probe::Passive::Secrets.leaked?(pattern, gate, text) } }
    ["sk_live_yourSecretKeyHere1234", "ghp" + "_1234567890abcdefghijklmnopqrstuvwxyz", "ghp" + "_#{"a" * 36}",
     "github_pat_YOUR_TOKEN_GOES_RIGHT_HERE", "AKIAABCDEFGHIJKLMNOP", "npm_#{"A" * 36}", "xoxb-your-token-123"]
      .each { |text| {text, matched.call(text)}.should eq({text, false}) }
    # A database password may be any of it, and so may its host.
    ["postgres://app:kX12345678Lq@db.example-app.io/x", "Server=db.your-corp.net;Database=app;User Id=sa;Password=Tr0ub4dor&3"]
      .each { |text| {text, matched.call(text)}.should eq({text, true}) }
  end

  it "knows the connection string and the machine key of a .NET configuration" do
    label = ->(text : String) { Gori::Probe::Passive::Secrets.patterns.select { |pattern, _, gate| Gori::Probe::Passive::Secrets.leaked?(pattern, gate, text) }.map(&.[1]) }
    string = "database connection string with a password"
    {
      %(connectionString="Data Source=SQL01;Initial Catalog=App;User ID=sa;Password=Tr0ub4dor3" providerName) => [string],
      %({"Default":"Host=db1;Port=5432;Database=app;Username=app;Password=Tr0ub4dor3"})                       => [string],
      %(<machineKey validationKey="#{"9F3A" * 16}" decryptionKey="AutoGenerate" />)                           => ["ASP.NET machineKey"],
      "Server=localhost;Database=app;User Id=sa;Password=Tr0ub4dor3"                                          => [] of String,
      "Server=db1;Database=app;User Id=sa;Password=<password>"                                                => [] of String,
      "Server=db1;Database=app;Integrated Security=true"                                                      => [] of String,
      "server=r;user=o.user;password=o.password;connect()"                                                    => [] of String,
    }.each { |text, labels| {text, label.call(text)}.should eq({text, labels}) }
    # What a script puts there, and the words of a README when they are all there is.
    ["getPass(a);", "arguments[3];", "null;", "r+o;", "a.b.c;", "postgres", "P@ssw0rd;", "admin", "change-me;", "tiger;", "12345678;", "REDACTED", "UserPassword", "Str0ngP@ssword!;", "enter_password_here"]
      .each { |value| {value, label.call("Server=db1;User Id=sa;Password=#{value}")}.should eq({value, [] of String}) }
    ["dec(get(a));", "t[k].v;", "atob(e.getItem(", "f()", "x[0];"]
      .each { |value| {value, label.call("Server=db1;User Id=sa;Password=#{value}")}.should eq({value, [] of String}) }
    # The user's name again is a compose file's, on a host with no dot.
    label.call("Host=rabbitmq;Username=guest;Password=guest;").should be_empty
    label.call("Host=mq.acme.test;Username=guest;Password=guest;").should eq([string])
    label.call("Host=rabbitmq;Username=guest;Password=guest7Yq;").should eq([string])
    ["k7Qz(m2!Lp9;", "Zt[84kfLq1;", "k9$Lm2!x;", "Summer2024!;", "app_7Yq2", "admin@2023corp;", "testing-Blue42;", "Abc+def12/==;"]
      .each { |value| {value, label.call("Server=db1;User Id=sa;Password=#{value}")}.should eq({value, [string]}) }
    ["Server=a;User=x;" * 16_000 + ";Password=", "Server=a;user=b;password=o.p;" * 9_000, "password=" + "user=Host=a;" * 20_000,
     ("Host=a;" * 6 + "user=b;" * 6 + "password=" + "_" * 100 + ";") * 1_500].each do |dense|
      Time.measure { label.call(dense) }.should be < 250.milliseconds
    end
  end

  it "is through a script of nothing but token beginnings at once" do
    script = "-eyJ" * 60_000 + "%."
    Time.measure { Gori::Probe::Passive::Secrets.jwt[0].matches?(script).should be_false }.should be < 100.milliseconds
    Gori::Probe::Passive::Secrets.jwt[0].matches?("#{script} #{PROBE_JWT}").should be_true
    Gori::Probe::Passive::Secrets.jwt[0].matches?("eyJ#{"a" * 9}.#{"b" * 10}.#{"c" * 10}").should be_false
    Gori::Probe::Passive::Secrets.jwt[0].matches?("eyJ#{"a" * 10}.#{"b" * 10}.#{"c" * 10}").should be_true
  end

  it "reads a SendGrid key at its own length only" do
    with_store do |store|
      hits = ->(value : String) {
        probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", content_type: "application/json", body: %({"v":"#{value}"}))
          .select(&.code.==("secret_in_body")).map(&.evidence)
      }
      hits.call("SG.#{token(22)}.#{token(43)}").should eq(["SendGrid API key"])
      hits.call("SG.#{token(18)}.#{token(20)}").should be_empty
      hits.call("SG.#{token(22)}.#{token(60)}").should be_empty
    end
  end

  it "reads the password of a connection string in any of its spellings" do
    with_store do |store|
      {"Password", "password", "Pwd", "PWD", "pwd"}.each do |name|
        body = %({"cs":"Server=db.acme.test;Database=shop;User Id=app;#{name}=t0pS3cr3tV4lue;Encrypt=True"})
        probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", content_type: "application/json", body: body)
          .map(&.code).should contain("secret_in_body"), name
      end
    end
  end

  it "passes over the signed address of a file, however it is escaped" do
    aws = Gori::Probe::Passive::Secrets.patterns.find! { |entry| entry[1] == Gori::Probe::Passive::Secrets::AWS_KEY_ID }
    leaked = ->(text : String) { Gori::Probe::Passive::Secrets.disclosed?(aws[0], aws[2], text) }
    ["%3D", "%253D", "\\u003d", "\\u003e", "\\x3d"].each do |sign|
      {sign, leaked.call("https://b.s3.amazonaws.com/a.png?AWSAccessKeyId#{sign}#{PROBE_AWS_KEY_ID}&Expires=1")}.should eq({sign, false})
      {sign, leaked.call("key#{sign}#{PROBE_AWS_KEY_ID}")}.should eq({sign, true}) unless sign == "%253D"
    end
  end

  it "knows the keys of Toss Payments, Paddle and the services that speak OpenAI's protocol" do
    label = ->(text : String) { Gori::Probe::Passive::Secrets.patterns.select { |pattern, _, gate| Gori::Probe::Passive::Secrets.leaked?(pattern, gate, text) }.map(&.[1]) }
    tail, hex = PROBE_KEY_TAIL, "3f9c0e7b52d84a16" * 2
    {
      %(k="live_sk_#{tail[0, 28]}")                                          => "Toss Payments secret key",
      %(btoa("live_gsk_#{tail[0, 28]}:"))                                    => "Toss Payments secret key",
      "pdl_live_apikey_#{tail.downcase[0, 26]}_#{tail[0, 22]}_#{tail[0, 3]}" => "Paddle API key",
      %({apiKey:"sk-#{hex}",baseURL:"https://api.deepseek.com"})             => "AI service API key",
      %({"Authorization":"Bearer sk-#{hex}"})                                => "AI service API key",
      "DASHSCOPE_API_KEY=sk-#{hex}\n"                                        => "AI service API key",
      %(const API_KEY = 'sk-#{tail}#{tail[0, 12]}';)                         => "AI service API key",
      %("{\\"api_key\\":\\"sk-#{hex}\\"}")                                   => "AI service API key",
    }.each { |text, name| {text, label.call(text)}.should eq({text, [name]}) }
    # The keys made for a page, those for tests, a file in Slovak, and a guide's command.
    ["live_ck_#{tail[0, 28]}", "live_gck_#{tail[0, 28]}", "test_sk_#{tail[0, 28]}", "pdl_sdbx_apikey_#{tail.downcase[0, 26]}_#{tail[0, 22]}_#{tail[0, 3]}",
    # A key of a list or a cache, and OpenAI's own, which has a pattern.
     %({"cacheKey":"sk-#{hex}"}), %(jsx(Row,{key:"sk-#{hex}"})), %({storageKey:"sk-#{"abcdefgh" * 6}"}),
     %(p+"data/sk-#{hex}.json"), %({sk:"sk-#{hex}"}), %(localeKey:"sk-#{hex}.js"), %(curl -H "Authorization: Bearer sk-#{hex}")]
      .each { |text| {text, label.call(text)}.should eq({text, [] of String}) }
  end

  it "passes over a key that somebody typed for a guide" do
    matched = ->(text : String) { Gori::Probe::Passive::Secrets.patterns.any? { |pattern, _, gate| Gori::Probe::Passive::Secrets.leaked?(pattern, gate, text) } }
    ["ghp" + "_abc123def456ghi789jkl012mno345pqr678", "sk-proj-" + "abc123def456ghi789jkl012mno345pqr678stu901vwx", "sk_live" + "_a1b2c3d4e5f6g7h8i9j0k1l2"]
      .each { |text| {text, matched.call(text)}.should eq({text, false}) }
    matched.call("postgres://app:abc123Lq9z@db.acme.io/x").should be_true
    # A password may well be typed like that, and a host be named so.
    matched.call("jdbc:mysql://db1.corp.test:3306/app?user=app&password=Abcd1234!").should be_true
    matched.call("jdbc:mysql://app.abc123xyz.rds.acme.test:3306/app?user=app&password=#{PROBE_KEY_TAIL[0, 14]}").should be_true
    openai = "sk-#{PROBE_KEY_TAIL[0, 20]}" + "T3BlbkFJ" + PROBE_KEY_TAIL[0, 20]
    Gori::Probe::Passive::Secrets.patterns.count { |pattern, _, gate| Gori::Probe::Passive::Secrets.leaked?(pattern, gate, %(apiKey:"#{openai}")) }.should eq(1)
  end
end
