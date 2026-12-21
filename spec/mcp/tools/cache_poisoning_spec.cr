require "../../spec_helper"

# A caching origin on 127.0.0.1 that reflects `X-Forwarded-Host` and keys on the request-target
# alone (the buster removed when `ignore_buster`), so the header is unkeyed.
private class ReflectingCacheOrigin
  getter requests = [] of String
  @entries = {} of String => String

  def initialize(@ignore_buster = false)
    @server = TCPServer.new("127.0.0.1", 0)
    spawn do
      while conn = @server.accept?
        serve(conn)
      end
    rescue
    end
  end

  def port : Int32
    @server.local_address.port
  end

  def close : Nil
    @server.close rescue nil
  end

  private def serve(conn : TCPSocket) : Nil
    spawn do
      head = [] of String
      while (line = conn.gets("\r\n", chomp: true)) && !line.empty?
        head << line
      end
      @requests << head.join("\n")
      target = head.first.split[1]
      key = @ignore_buster ? target.sub(/[?&]__gori_cache_bust=[0-9a-f]+/, "") : target
      cache = "HIT"
      body = @entries[key]? || begin
        cache = "MISS"
        xfh = head.find(&.starts_with?("X-Forwarded-Host: ")).try(&.lchop("X-Forwarded-Host: "))
        @entries[key] = xfh ? %(<script src="//#{xfh}/a.js"></script>) : "page"
      end
      conn << "HTTP/1.1 200 OK\r\nX-Cache: #{cache}\r\nContent-Length: #{body.bytesize}\r\n" \
              "Connection: close\r\n\r\n#{body}"
      conn.flush rescue nil
    rescue
    ensure
      conn.close rescue nil
    end
  end
end

private def poisoning_flow(store : Gori::Store, port : Int32) : Int64
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "http", host: "127.0.0.1", port: port,
    method: "GET", target: "/home", http_version: "HTTP/1.1",
    head: "GET /home HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n\r\n".to_slice,
    source: Gori::FlowSource::Kind::Proxy))
  store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200,
    head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))
  store.flush
  id
end

describe "MCP cache_poisoning_check" do
  it "reports an unkeyed header as poisoned, with a note" do
    origin = ReflectingCacheOrigin.new
    begin
      with_store do |store|
        id = poisoning_flow(store, origin.port)
        result = tools_for(store).call("cache_poisoning_check",
          JSON.parse(%({"flow_id":#{id},"headers":["X-Forwarded-Host"],"params":"utm","allow_unscoped":true})))
        result.is_error.should be_false
        report = JSON.parse(result.text)
        report["poisoned"].as_bool.should be_true
        report["buster_keyed"].as_bool.should be_true
        header, param = report["inputs"].as_a
        header["verdict"].as_s.should eq("poisoned")
        header["probe_cache"].as_s.should eq("hit")
        header["note"].as_s.should contain("never sent it")
        store.probe_planted(header["canary"].as_s).try(&.name).should eq("X-Forwarded-Host")
        param["kind"].as_s.should eq("param")
        param["verdict"].as_s.should eq("clean")
        report["sent"].as_i.should eq(6)
        origin.requests.size.should eq(6)
      end
    ensure
      origin.close
    end
  end

  it "injects nothing and says so when a fresh buster is already a cache hit" do
    origin = ReflectingCacheOrigin.new(ignore_buster: true)
    begin
      with_store do |store|
        id = poisoning_flow(store, origin.port)
        tools = tools_for(store)
        args = JSON.parse(%({"flow_id":#{id},"headers":["X-Forwarded-Host"],"allow_unscoped":true}))
        # A first run warms the shared entry: the buster is ignored, so the next preflight hits.
        tools.call("cache_poisoning_check", args)
        origin.requests.clear
        report = JSON.parse(tools.call("cache_poisoning_check", args).text)
        report["buster_keyed"].as_bool.should be_false
        report["inputs"][0]["verdict"].as_s.should eq("review")
        report["inputs"][0]["note"].as_s.should contain("Nothing was injected")
        origin.requests.size.should eq(1)
        origin.requests.none?(&.includes?("X-Forwarded-Host")).should be_true
      end
    ensure
      origin.close
    end
  end

  it "refuses a call with no input, a value without the canary, and a container entry" do
    with_store do |store|
      tools = tools_for(store)
      [%({"flow_id":1}), %({"flow_id":1,"headers":["X-Host: evil.test"]}),
       %({"flow_id":1,"params":[{"utm":1}]})].each do |raw|
        result = tools.call("cache_poisoning_check", JSON.parse(raw))
        result.is_error.should be_true
        result.error_code.should eq("INVALID_ARGUMENT")
      end
      tools.call("cache_poisoning_check", JSON.parse(%({"flow_id":1,"headers":["X-Host: evil.test"]})))
        .text.should contain("{canary}")
    end
  end

  it "answers NOT_FOUND for an unknown flow" do
    with_store do |store|
      result = tools_for(store).call("cache_poisoning_check", JSON.parse(%({"flow_id":999,"headers":["X-Host"]})))
      result.error_code.should eq("NOT_FOUND")
    end
  end
end
