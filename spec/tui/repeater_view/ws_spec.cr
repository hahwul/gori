require "../../spec_helper"

include Gori::Tui

private HANDSHAKE = "GET /chat?t=$ENV.TOKEN HTTP/1.1\r\nHost: h.test\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
                    "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\nX-Trace: $ENV.TOKEN\r\n\r\n"

# The snapshot `gori mcp get_repeater_context` reads is written to the project file.
describe "RepeaterView#write_mcp_fields on a WebSocket tab" do
  it "names an env value's token and never the value, while the dial still gets the value" do
    with_env_syntax(Gori::Env::Syntax::Namespaced) do
      previous = Gori::Settings.project_env_vars
      Gori::Settings.project_env_vars = [{"TOKEN", "sekret-value"}]
      Gori::Env.bump_highlight_rev
      begin
        view = RepeaterView.new
        view.restore("wss://h.test", HANDSHAKE, false, true, ws_messages: [Gori::Store::WsOutMessage.text("hi $ENV.TOKEN")])
        json = JSON.build { |j| j.object { view.write_mcp_fields(j) } }
        json.should_not contain("sekret-value")
        JSON.parse(json)["upgrade_request"].as_s.should eq(HANDSHAKE)
        String.new(view.ws_upgrade_bytes).should eq(HANDSHAKE.gsub("$ENV.TOKEN", "sekret-value"))
      ensure
        Gori::Settings.project_env_vars = previous
        Gori::Env.bump_highlight_rev
      end
    end
  end
end
