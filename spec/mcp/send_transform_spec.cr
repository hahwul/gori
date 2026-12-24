require "../spec_helper"

# `send_request{change_method, body_as}` (DESIGN.md §7, 2026-11-29): the rewrite is `Plan.build`'s
# and `Repeater::Transform`'s (spec/repeater/plan_spec.cr, transform_spec.cr); this is the MCP
# adapter — the arguments, the `transformed` report, the refusal shape and `verbatim`.

# A one-shot-per-connection origin that records what each connection carried.
private class TransformOrigin
  getter port : Int32
  getter seen = [] of String

  def initialize
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.local_address.port
    spawn { serve }
  end

  private def serve : Nil
    while conn = @server.accept?
      buf = Bytes.new(16384)
      n = 0
      begin
        conn.read_timeout = 500.milliseconds
        n = conn.read(buf)
      rescue IO::Error
      end
      @seen << String.new(buf[0, n])
      begin
        conn << "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
        conn.flush
      rescue IO::Error
      end
      conn.close rescue nil
    end
  rescue IO::Error
  end

  def close : Nil
    @server.close rescue nil
  end
end

private def send_args(port : Int32, extra : String) : JSON::Any
  JSON.parse(%({"url":"http://127.0.0.1:#{port}/api","method":"POST",) +
             %("headers":{"Content-Type":"application/json"},"body":"{\\"a\\":\\"1 2\\",\\"b\\":3}",) +
             %("allow_unscoped":true,#{extra}}))
end

describe "MCP send_request change_method / body_as" do
  it "converts the body, then changes the method, and says so in `transformed`" do
    with_store do |store|
      origin = TransformOrigin.new
      begin
        r = tools_for(store).call("send_request", send_args(origin.port, %("body_as":"form","change_method":true)))
        r.is_error.should be_false
        j = JSON.parse(r.text)
        j["status"].as_i.should eq(200)
        j["transformed"].as_a.map(&.as_s).should eq([
          "converted the body from JSON to form-urlencoded",
          "changed the method from POST to GET and moved the body into the query",
        ])
        origin.seen.first.should start_with("GET /api?a=1+2&b=3 HTTP/1.1\r\n")
        origin.seen.first.should_not contain("Content-Type")
        # `effective_request` is the request that went out, not the one named.
        j["effective_request"].to_json.should contain("a=1+2")
      ensure
        origin.close
      end
    end
  end

  it "sends the request as named, with no `transformed`, when neither is passed" do
    with_store do |store|
      origin = TransformOrigin.new
      begin
        r = tools_for(store).call("send_request", send_args(origin.port, %("record_history":false)))
        r.is_error.should be_false
        JSON.parse(r.text)["transformed"]?.should be_nil
        origin.seen.first.should end_with(%({"a":"1 2","b":3}))
      ensure
        origin.close
      end
    end
  end

  it "refuses what cannot convert as INVALID_ARGUMENT on the argument, and sends nothing" do
    with_store do |store|
      origin = TransformOrigin.new
      begin
        r = tools_for(store).call("send_request", JSON.parse(
          %({"url":"http://127.0.0.1:#{origin.port}/","method":"POST","headers":{"Content-Type":"application/json"},) +
          %("body":"[1]","allow_unscoped":true,"body_as":"xml"})))
        r.is_error.should be_true
        r.error_code.should eq("INVALID_ARGUMENT")
        r.field.should eq("body_as")
        r.text.should contain("not an object at its top level")
        origin.seen.should be_empty
        store.count.should eq(0)
      ensure
        origin.close
      end
    end
  end

  # `url`/`raw` expand `$ENV` before the transform, so a refusal quoting body text would quote
  # the value: masked as this tool's other errors are.
  it "masks an env value the refusal would quote" do
    with_store do |store|
      Gori::Env.set_project_var(store, "TOK", "s3cr3t-value").should be_true
      token = Gori::Env.spell("TOK", Gori::Env::Namespace::Env)
      args = JSON.build do |j|
        j.object do
          j.field "url", "http://127.0.0.1:1/a"
          j.field "method", "POST"
          j.field "headers", {"Content-Type" => "application/x-www-form-urlencoded"}
          j.field "body", "a=#{token}%zz"
          j.field "allow_unscoped", true
          j.field "body_as", "json"
        end
      end
      r = tools_for(store).call("send_request", JSON.parse(args))
      r.is_error.should be_true
      r.field.should eq("body_as")
      r.text.should contain("malformed %-escape")
      r.text.should_not contain("s3cr3t-value")
    end
  end

  it "refuses an unknown body_as, and either argument beside verbatim" do
    with_store do |store|
      tools = tools_for(store)
      bad = tools.call("send_request", send_args(1, %("body_as":"yaml")))
      bad.is_error.should be_true
      bad.field.should eq("body_as")
      v = tools.call("send_request", send_args(1, %("change_method":true,"verbatim":true)))
      v.is_error.should be_true
      v.field.should eq("change_method")
      v.text.should contain("verbatim")
    end
  end

  it "rewrites a saved repeater before its tokens expand, and leaves its stored response alone" do
    with_store do |store|
      origin = TransformOrigin.new
      begin
        Gori::Env.set_project_var(store, "TOK", "s3cr3t").should be_true
        token = Gori::Env.spell("TOK", Gori::Env::Namespace::Env)
        body = %({"t":"#{token}"})
        request = "POST /api HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\n" \
                  "Content-Length: #{body.bytesize}\r\n\r\n#{body}"
        id = store.insert_repeater("http://127.0.0.1:#{origin.port}", request.to_slice, false, true, nil, 0)
        r = tools_for(store).call("send_request", JSON.parse(%({"repeater_id":#{id},"allow_unscoped":true,"body_as":"form"})))
        r.is_error.should be_false
        origin.seen.first.should end_with("Content-Length: 8\r\n\r\nt=s3cr3t")
        j = JSON.parse(r.text)
        j["repeater_response_written"].as_bool.should be_false
        j["repeater_response_note"].as_s.should contain("change_method/body_as rewrote this send")
        store.get_repeater(id).not_nil!.response_head.should be_nil
      ensure
        origin.close
      end
    end
  end

  # The captured bytes spell `%24ENV.PASS`, so a row tied to that flow read the decoded name as typed.
  it "saves a converted flow with its names still the capture's" do
    with_env_syntax(Gori::Env::Syntax::Namespaced) do
      {true, false}.each do |recorded|
        with_store do |store|
          origin = TransformOrigin.new
          begin
            body = "a=%24ENV.PASS&b=1"
            id = store.insert_flow(Gori::Store::CapturedRequest.new(
              created_at: 1_i64, scheme: "http", host: "127.0.0.1", port: origin.port, method: "POST", target: "/",
              http_version: "HTTP/1.1", source: Gori::FlowSource::Kind::Proxy, body: body.to_slice,
              head: "POST / HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice))
            r = tools_for(store).call("send_request", JSON.parse({"flow_id" => id, "body_as" => "json", "allow_unscoped" => true,
                                                                  "save_as_repeater" => true, "record_history" => recorded}.to_json))
            r.is_error.should be_false
            row = store.repeaters.first
            String.new(row.request).should contain(%({"a":"$ENV.PASS","b":"1"}))
            row.captured?.should be_true
            row.flow_id.should_not eq(id)
            row.flow_id.nil?.should eq(!recorded)
            Gori::Repeater::DraftMarkers.evidence?(store, row).should be_true
          ensure
            origin.close
          end
        end
      end
    end
  end
end
