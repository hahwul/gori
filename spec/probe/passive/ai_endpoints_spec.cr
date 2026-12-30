require "../../spec_helper"
require "../../support/probe_harness"

private BROWSER = "User-Agent: Mozilla/5.0\r\nOrigin: https://acme.test\r\n"

private def chat(store, req_body : String, *, host = "acme.test", req_headers = BROWSER, status = 200) : Array(String?)
  detail = probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nContent-Type: application/json\r\n\r\n", status: status, host: host,
    content_type: "application/json", body: %({"reply":"hi"}), method: "POST", target: "/api/chat", req_headers: req_headers, req_body: req_body)
  probe_check(Gori::Probe::Passive::AiEndpoints.new, detail).select(&.code.==("llm_client_prompt")).map(&.evidence)
end

private LIST = %({"jsonrpc":"2.0","id":1,"method":"tools/list"})

private def tools(store, result : String, *, req_headers = "", target = "/mcp", ct = "application/json")
  detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: #{ct}\r\n\r\n", content_type: ct, body: result, method: "POST",
    target: target, req_headers: "Content-Type: application/json\r\n#{req_headers}", req_body: LIST)
  probe_check(Gori::Probe::Passive::AiEndpoints.new, detail).select(&.code.==("mcp_open_tools")).map { |d| {d.severity, d.evidence} }
end

private def listed(tools : String) : String
  %({"jsonrpc":"2.0","id":1,"result":{"tools":[#{tools}]}})
end

describe Gori::Probe::Passive::AiEndpoints do
  it "flags a system prompt the browser sends" do
    with_store do |store|
      chat(store, %({"model":"m","messages":[{"role":"system","content":"You are Acme's agent."},{"role":"user","content":"hi"}]}))
        .should eq(["a system message in the request"])
      chat(store, %({"message":"hi","systemPrompt":"You are the support agent of Acme."})).should eq([%("systemPrompt" in the request)])
      chat(store, %({"system":"You are the support agent of Acme.","messages":[{"role":"user","content":"hi"}]})).should eq([%("system" in the request)])
    end
  end

  it "leaves requests with no prompt, a vendor's own API, other clients and refusals" do
    with_store do |store|
      prompt = %({"messages":[{"role":"system","content":"You are Acme's agent."}]})
      chat(store, %({"messages":[{"role":"user","content":"what is a system role?"}]})).should be_empty
      chat(store, %({"system":"You are the support agent of Acme."})).should be_empty
      chat(store, %({"systemPrompt":"default","messages":[]})).should be_empty
      chat(store, %({"user":{"role":"system"}})).should be_empty
      chat(store, prompt, host: "api.openai.com").should be_empty
      chat(store, prompt, host: "localhost").should be_empty
      chat(store, prompt, req_headers: "User-Agent: python-requests/2\r\n").should be_empty
      chat(store, prompt, status: 400).should be_empty
    end
  end

  it "flags an MCP server that lists its tools to anyone, higher when one acts" do
    with_store do |store|
      tools(store, listed(%({"name":"search_docs"},{"name":"get_page"})))
        .should eq([{Gori::Store::Severity::Low, "2 tools: search_docs get_page"}])
      tools(store, listed(%({"name":"get_page"},{"name":"runQuery"},{"name":"delete-user"})), req_headers: "Mcp-Session-Id: abc123\r\n")
        .should eq([{Gori::Store::Severity::Medium, "3 tools: runQuery delete-user"}])
      tools(store, listed(%({"name":"start_time"},{"name":"close_price"}))).map(&.[0]).should eq([Gori::Store::Severity::Low])
      tools(store, listed(%({"name":"book_flight"}))).map(&.[0]).should eq([Gori::Store::Severity::Medium])
      tools(store, "event: message\ndata: #{listed(%({"name":"get_page"}))}\n\n", ct: "text/event-stream")
        .should eq([{Gori::Store::Severity::Low, "1 tool: get_page"}])
    end
  end

  it "believes the server's own hints over the name" do
    with_store do |store|
      tools(store, listed(%({"name":"run_search","annotations":{"readOnlyHint":true}})))[0][0].should eq(Gori::Store::Severity::Low)
      tools(store, listed(%({"name":"sync","annotations":{"destructiveHint":true}})))[0][0].should eq(Gori::Store::Severity::Medium)
    end
  end

  it "leaves a caller with a credential, an empty list and an error" do
    with_store do |store|
      one = listed(%({"name":"get_page"}))
      {"Authorization: Bearer x\r\n", "X-Api-Key: x\r\n", "Cookie: session=k3j9x7q2m5v8b1n4\r\n"}.each do |header|
        tools(store, one, req_headers: header).should be_empty, header
      end
      tools(store, one, target: "/mcp?api_key=abc").should be_empty
      tools(store, listed("")).should be_empty
      tools(store, %({"jsonrpc":"2.0","id":1,"error":{"code":-32001,"message":"Unauthorized"}})).should be_empty
    end
  end

  it "leaves a prompt that belongs to no conversation" do
    with_store do |store|
      chat(store, %({"systemMessage":"Scheduled maintenance on Sunday at 10pm"})).should be_empty
      chat(store, %({"name":"Helper","systemPrompt":"You are my own assistant for recipes."})).should be_empty
      chat(store, %({"instructions":"Leave the parcel at the back door please","address":"x"})).should be_empty
      chat(store, %({"model":"m","input":"hi","instructions":"You are the support agent of Acme."})).should eq([%("instructions" in the request)])
    end
  end

  it "counts every kind of key as a credential, and leaves a server on this machine" do
    with_store do |store|
      one = listed(%({"name":"get_page"}))
      {"x-functions-key: x\r\n", "Ocp-Apim-Subscription-Key: x\r\n", "X-Goog-Api-Key: x\r\n"}.each do |header|
        tools(store, one, req_headers: header).should be_empty, header
      end
      tools(store, one, target: "/mcp?code=abc").should be_empty
      tools(store, one, target: "/api/mcp/s/#{PROBE_KEY_TAIL}/mcp").should be_empty
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", content_type: "application/json", body: one, method: "POST",
        host: "127.0.0.1", target: "/mcp", req_body: LIST)
      probe_check(Gori::Probe::Passive::AiEndpoints.new, detail).should be_empty
    end
  end

  it "reads the verb of a tool before its nouns" do
    with_store do |store|
      tools(store, listed(%({"name":"get_order_status"},{"name":"search_blog_post"},{"name":"getLastUpdate"})))[0][0]
        .should eq(Gori::Store::Severity::Low)
    end
  end

  it "leaves an invitation, and an assistant or a workflow its owner saves" do
    with_store do |store|
      [%({"variables":{"input":[{"email":"bob@acme.test","role":"developer"}]}}),
       %({"name":"Helper","systemPrompt":"You are my own assistant for recipes.","greeting":{"text":"Hi"},"starters":[{"prompt":"What now?"}]}),
       %({"nodes":[{"parameters":{"text":"x"}},{"options":{"systemMessage":"You are my own helper for recipes."}}]}),
      ].each { |body| chat(store, body).should be_empty, body }
    end
  end

  it "reads the author of a message in either order, and a prompt in any script" do
    with_store do |store|
      [%({"messages":[{"content":"You are \\"Acme\\".","role":"system"},{"role":"user","content":"hi"}]}),
       %({"messages":[{"parts":[{"type":"text","text":"You are Acme."}],"id":"1","role":"system"},{"role":"user","parts":[]}]}),
       %({"options":{"systemPrompt":"You are the support agent of Acme."},"message":"hi"}),
       %({"systemPrompt":"あなたは株式会社アクメのサポート担当者です。丁寧に答えてください。","message":"こんにちは"}),
      ].each { |body| chat(store, body).size.should eq(1), body }
    end
  end

  it "weighs every word of a tool's name" do
    with_store do |store|
      {"shop_get_order", "blog_post_search", "order_status", "get_workflow_run"}.each do |name|
        tools(store, listed(%({"name":"#{name}"})))[0][0].should eq(Gori::Store::Severity::Low), name
      end
      {"fetch_and_run", "bulk_delete_status", "create_issue", "runCommand"}.each do |name|
        tools(store, listed(%({"name":"#{name}"})))[0][0].should eq(Gori::Store::Severity::Medium), name
      end
    end
  end

  it "believes the verb a tool's name opens on" do
    with_store do |store|
      {"update_user_info", "set_status", "create_history", "send_query"}.each do |name|
        tools(store, listed(%({"name":"#{name}"})))[0][0].should eq(Gori::Store::Severity::Medium), name
      end
    end
  end

  it "reads a Gemini request, and a history under a name of its own" do
    with_store do |store|
      [%({"contents":[{"parts":[{"text":"hi"}],"role":"user"}],"systemInstruction":{"parts":[{"text":"You are the support agent of Acme."}],"role":"user"}}),
       %({"message":"hi","chatHistory":[{"role":"system","content":"You are the support agent of Acme."},{"role":"user","content":"hello"}]}),
      ].each { |body| chat(store, body).size.should eq(1), body }
    end
  end

  it "counts a verb that is a noun elsewhere only where a tool's name opens on it" do
    with_store do |store|
      {"change_password", "close_issue", "book_appointment", "enable_user", "github_assign_role", "change_price", "change_booking_date", "archive_logs"}.each do |name|
        tools(store, listed(%({"name":"#{name}"})))[0][0].should eq(Gori::Store::Severity::Medium), name
      end
      {"browse_book", "change_history", "change_log", "book_availability", "schedule", "summarize_comment"}.each do |name|
        tools(store, listed(%({"name":"#{name}"})))[0][0].should eq(Gori::Store::Severity::Low), name
      end
    end
  end
end
