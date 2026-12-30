require "../../spec_helper"
require "../../support/probe_harness"

private def templates(store, target : String, body : String, *, type = "application/json", method = "POST", headers = "Origin: https://acme.test\r\n", status = 200)
  detail = probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nContent-Type: application/json\r\n\r\n", status: status, content_type: "application/json", body: "{}",
    target: target, method: method, req_body: body, req_headers: "Content-Type: #{type}\r\n#{headers}")
  probe_check(Gori::Probe::Passive::TemplateInParam.new, detail).map(&.evidence)
end

private def text(value : String) : String
  {"body" => value}.to_json
end

describe Gori::Probe::Passive::TemplateInParam do
  it "flags the expressions of several engines where the address says template" do
    with_store do |store|
      ["{{ user.first_name }}", "{{name|upper}}", "{{ config['KEY'] }}", "{{#if paid}}", "{{ price(3) }}", "{% if user.vip %}", "{%- for a in b -%}",
       "<%= invoice.total %>", "${user.name!\"friend\"}"].each do |expression|
        templates(store, "/api/mail-templates/3", text("Hi #{expression}!"), method: "PUT").should eq(["body (JSON): #{expression}"]), expression
      end
      {"/api/templates/preview", "/api/notificationTemplates", "/newsletters/5", "/api/emails/5/preview", "/api/invoice/template", "/render"}.each do |path|
        templates(store, path, text("Hi {{ user.name }}")).size.should eq(1), path
      end
    end
  end

  it "goes by the parameter's name too, and reads a form" do
    with_store do |store|
      templates(store, "/api/settings", %({"emailTemplate":"Dear {{ customer.name }}"})).should eq(["emailTemplate (JSON): {{ customer.name }}"])
      {"source", "html_source"}.each { |name| templates(store, "/api/email-templates/3", {name => "Hi {{ user.name }}, welcome"}.to_json, method: "PUT").size.should eq(1), name }
      templates(store, "/api/settings/invite", %({"emailBody":"{{ inviter.name }} invited you"})).size.should eq(1)
      templates(store, "/newsletter/preview", "body=Hi+%7B%7B+user.name+%7D%7D", type: "application/x-www-form-urlencoded").should eq(["body (form): {{ user.name }}"])
    end
  end

  it "says nothing of a word that is only replaced, and of other braces" do
    with_store do |store|
      ["{{first_name}}", "{{ name }}", "{{}}", "${name}", "${{ secrets.TOKEN }}", "*|FNAME|*", "{ user.name }", "100% {a}", "<%body%>", "utm_campaign={{campaign.name}}&ad={{ad.id}}", "https://acme.test/?c={{campaign.name}}", "{{campaign.name}} - {{ad.name}}", "/customers/{{ row.id }}", "{{home.url}}/app?q={{event.value}}", "`Hi ${user.name}`"].each do |value|
        templates(store, "/api/mail-templates/3", text(value)).should be_empty, value
      end
    end
  end

  it "says nothing where such text is written about, translated or run by something else" do
    with_store do |store|
      {"/api/posts/5/comments", "/locales/add/en/translation", "/rest/workflows/3", "/api/prompts/templates/3", "/api/pages/3", "/api/chat", "/api/snippets", "/api/markdown/render", "/api/documents/7/content", "/api/code-templates/3", "/api/v2/job_templates/9/launch/"}.each do |path|
        templates(store, path, text("use {{ user.name }}")).should be_empty, path
      end
      templates(store, "/api/dashboards/12", %({"tooltipTemplate":"<b>{{ point.y }}</b>"})).should be_empty
      templates(store, "/api/render", %({"latex":"P{{A|B}}"})).should be_empty
      templates(store, "/api/messages/send", %({"emailBody":"why does {{ user.name }} print nothing?"})).should be_empty
      templates(store, "/graphql", %({"operationName":"SaveTemplate","query":"mutation SaveTemplate{ saveTemplate { id { a.b } } }","variables":{"id":3}})).should be_empty
    end
  end

  it "says nothing of a query, of another site's page and of a refusal" do
    with_store do |store|
      templates(store, "/api/templates?id={{item.id}}", %({"a":1})).should be_empty
      templates(store, "/render", text("{{ user.name }}"), headers: "Origin: https://other.example\r\n").should be_empty
      templates(store, "/render", text("{{ user.name }}"), status: 422).should be_empty
      templates(store, "/render", text("{{ user.name }}"), headers: "User-Agent: sqlmap/1.8\r\n").should be_empty
    end
  end

  it "tells a filter from the named argument of a wiki's template" do
    with_store do |store|
      {"{{Cite web|url=https://a.test|title=x}}", "{{Cite web | url = https://a.test}}"}.each { |value| templates(store, "/api/templates/preview", text(value)).should be_empty, value }
      {"{{ name | upper }}", "{{ price | round(2) }}", %({{ name | default: "you" }}), "{{ a | join(d='=') }}"}.each { |value| templates(store, "/api/templates/preview", text(value)).size.should eq(1), value }
    end
  end
end
