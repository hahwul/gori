require "../../spec_helper"
require "../../support/dom_reports"
require "socket"

# The DOM hooks over HTTP/1.1: what the browser gets, what the origin is asked, and what
# History keeps, on real sockets.

private NAVIGATE = "Sec-Fetch-Dest: document\r\nAccept-Encoding: gzip\r\nIf-None-Match: \"e\"\r\n"
private PAGE     = "<!doctype html><html><head><title>t</title></head></html>"

# An origin that answers every request on every connection with `answer`, and hands over each
# request head it read. `answer` closes the connection when it says `Connection: close`.
private def origin(answer : String) : {TCPServer, Channel(String)}
  heads = Channel(String).new(16)
  server = TCPServer.new("127.0.0.1", 0)
  spawn do
    while conn = server.accept?
      spawn_answer(conn, answer, heads)
    end
  end
  {server, heads}
end

private def spawn_answer(conn : TCPSocket, answer : String, heads : Channel(String)) : Nil
  spawn do
    while head = Gori::Proxy::Codec::Http1.read_head(conn)
      heads.send(String.new(head))
      conn << answer
      conn.flush
      break if answer.includes?("Connection: close")
      if answer.includes?("chunked") && !answer.ends_with?("0\r\n\r\n")
        sleep 400.milliseconds
        break
      end
    end
  rescue IO::Error
  ensure
    conn.close
  end
end

private record Bench, client : TCPSocket, store : Gori::Store, hooks : Gori::Dom::Hooks,
  interceptor : Gori::Interceptor, heads : Channel(String), host : String do
  def get(extra : String = NAVIGATE, path : String = "/p") : {String, String}
    client << "GET #{path} HTTP/1.1\r\nHost: #{host}\r\n#{extra}\r\n"
    client.flush
    answer
  end

  def answer : {String, String}
    head = String.new(Gori::Proxy::Codec::Http1.read_head(client).not_nil!)
    resp = Gori::Proxy::Codec::Http1.parse_response_head(head.to_slice)
    framing, len = Gori::Proxy::Codec::Body.response_framing(resp, "GET")
    {head, String.new(Gori::Proxy::Codec::Body.read(client, framing, len) || Bytes.empty)}
  end

  def origin_head : String
    select
    when head = heads.receive then head
    when timeout(2.seconds) then raise "the origin got no request"
    end
  end

  # The newest finished flow.
  def flow : Gori::Store::FlowDetail
    100.times do
      if (row = store.recent_flows(1).first?) && !row.state.pending?
        return store.get_flow(row.id).not_nil!
      end
      sleep 10.milliseconds
    end
    raise "no finished flow"
  end
end

private def through(answer : String | {TCPServer, Channel(String)}, *, on : Bool = true, intercept : Bool = false,
                    wait : Time::Span = 2.seconds, rule : Bool = false, & : Bench ->) : Nil
  Gori::Proxy::ClientConn.stream_body_wait = wait
  server, heads = answer.is_a?(String) ? origin(answer) : answer
  with_store do |store|
    scope = Gori::Scope.load(store)
    scope.add("include", "host", "127.0.0.1")
    hooks = Gori::Dom::Hooks.new(scope, store)
    hooks.enable if on
    rules = Gori::Rules.new(store, store.match_rules)
    rules.page_hook = hooks
    rules.add(Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Body, "<title>t", "<title>ruled") if rule
    ic = Gori::Interceptor.new(scope)
    if intercept
      ic.toggle
      ic.set_direction(Gori::Interceptor::Direction::ResponseOnly)
    end
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, Gori::Proxy::StoreSink.new(store), rewriter: rules,
      interceptor: intercept ? ic : nil)
    proxy.start
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 5.seconds
    begin
      yield Bench.new(client, store, hooks, ic, heads, "127.0.0.1:#{server.local_address.port}")
    ensure
      client.close
      proxy.stop
      server.close
    end
  end
ensure
  Gori::Proxy::ClientConn.stream_body_wait = Gori::Proxy::ClientConn::STREAM_BODY_WAIT
end

private def response(body : String, head : String = "") : String
  "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n#{head}Content-Length: #{body.bytesize}\r\n\r\n#{body}"
end

describe "proxy: DOM hooks over HTTP/1.1" do
  it "gives the browser the hooked page and records the origin's" do
    through(response(PAGE, "Content-Security-Policy: script-src 'self'\r\nCache-Control: max-age=9\r\n")) do |b|
      head, body = b.get
      body.should eq(PAGE.sub("<head>", "<head>#{b.hooks.script.tag}"))
      head.should contain("Content-Security-Policy: script-src 'self' #{b.hooks.script.csp_hash}\r\n")
      head.should contain("Content-Length: #{body.bytesize}\r\n")
      head.should contain("Cache-Control: no-store\r\n")
      asked = b.origin_head
      asked.should contain("Accept-Encoding: identity\r\n")
      asked.should_not contain("If-None-Match")

      flow = b.flow
      String.new(flow.response_body.not_nil!).should eq(PAGE)
      String.new(flow.response_head.not_nil!).should contain("script-src 'self'\r\nCache-Control: max-age=9\r\n")
      String.new(flow.request_head).should contain("Accept-Encoding: identity\r\n")
      flow.row.advisory.to_s.should start_with("DOM hooks were on. ")

      # The connection is still framed: the next request on it is answered.
      b.get[1].should contain(b.hooks.script.tag)
    end
  end

  it "leaves a fetched fragment and every page alone when the hooks are off" do
    through(response(PAGE)) do |b|
      b.get("Sec-Fetch-Dest: empty\r\nAccept-Encoding: gzip\r\n")[1].should eq(PAGE)
      b.origin_head.should contain("Accept-Encoding: gzip\r\n")
      b.flow.row.advisory.should be_nil
    end
    through(response(PAGE), on: false) do |b|
      b.get[1].should eq(PAGE)
      b.origin_head.should contain("If-None-Match")
    end
  end

  it "hooks a chunked page and one that ends at the close" do
    chunked = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nTransfer-Encoding: chunked\r\n\r\n" \
              "6\r\n<head>\r\n3\r\n<p>\r\n0\r\n\r\n"
    through(chunked) do |b|
      head, body = b.get
      body.should eq("<head>#{b.hooks.script.tag}<p>")
      head.should_not contain("chunked")
    end
    through("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nConnection: close\r\n\r\n<head><p>") do |b|
      b.get[1].should eq("<head>#{b.hooks.script.tag}<p>")
      String.new(b.flow.response_body.not_nil!).should eq("<head><p>")
    end
  end

  it "forwards a page that arrives short or does not end, and says so" do
    short = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nConnection: close\r\nContent-Length: 99\r\n\r\n<head>"
    through(short) do |b|
      b.client << "GET /p HTTP/1.1\r\nHost: #{b.host}\r\n#{NAVIGATE}\r\n"
      b.client.gets_to_end.should end_with("\r\n\r\n<head>")
      b.flow.row.advisory.to_s.should contain("it did not arrive whole")
    end
    endless = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nTransfer-Encoding: chunked\r\n\r\n6\r\n<head>\r\n"
    through(endless, wait: 100.milliseconds) do |b|
      b.client << "GET /p HTTP/1.1\r\nHost: #{b.host}\r\n#{NAVIGATE}\r\n"
      b.client.gets("<head>").to_s.should contain("chunked")
      b.flow.row.advisory.to_s.should contain("it had not ended after 0.1 s")
    end
  end

  it "hooks a page a response-body rule reads too" do
    through(response(PAGE), rule: true) do |b|
      head, body = b.get
      body.should eq(PAGE.sub("<head>", "<head>#{b.hooks.script.tag}").sub("<title>t", "<title>ruled"))
      head.should contain("Content-Length: #{body.bytesize}\r\n")
      b.flow.row.advisory.to_s.should start_with("DOM hooks were on. ")
    end
  end

  # As without the hooks: a page that ends at the close has no idle limit (`relax_for_streaming_response`).
  it "streams a page that outlives the wait, however long it pauses, until its client leaves" do
    previous = Gori::Settings.io_timeout_secs
    Gori::Settings.io_timeout_secs = 1
    server = TCPServer.new("127.0.0.1", 0)
    more = Channel(Nil).new
    gone = Channel(Nil).new
    spawn do
      if conn = server.accept?
        Gori::Proxy::Codec::Http1.read_head(conn)
        conn << "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n<head>first"
        conn.flush
        more.receive
        conn << "LAST"
        conn.flush
        conn.gets_to_end rescue nil
        gone.send(nil)
      end
    end
    through({server, Channel(String).new}, wait: 100.milliseconds) do |b|
      b.client << "GET /p HTTP/1.1\r\nHost: #{b.host}\r\n#{NAVIGATE}\r\n"
      b.client.gets("first").to_s.should contain("<head>")
      sleep 1.2.seconds
      more.send(nil)
      b.client.gets("LAST").should eq("LAST")
      b.client.close
      select
      when gone.receive
      when timeout(2.seconds) then fail "the origin's connection outlived the client"
      end
      b.flow.row.advisory.to_s.should contain("it had not ended after 0.1 s")
    end
  ensure
    Gori::Settings.io_timeout_secs = previous if previous
  end

  it "says of an empty page it held what the browser got" do
    through(response(""), intercept: true) do |b|
      b.client << "GET /p HTTP/1.1\r\nHost: #{b.host}\r\n#{NAVIGATE}\r\n"
      item = nil.as(Gori::Interceptor::Item?)
      200.times { (item = b.interceptor.pending.first?) ? break : sleep(5.milliseconds) }
      b.interceptor.forward(item.not_nil!.id)
      b.answer[1].should eq(b.hooks.script.tag)
      b.flow.row.advisory.to_s.should start_with("DOM hooks were on. ")
    end
  end

  it "hooks a page the operator forwarded, and sends an edited one as written" do
    through(response(PAGE), intercept: true) do |b|
      {false, true}.each do |edit|
        b.client << "GET /p HTTP/1.1\r\nHost: #{b.host}\r\n#{NAVIGATE}\r\n"
        item = nil.as(Gori::Interceptor::Item?)
        200.times { (item = b.interceptor.pending.first?) ? break : sleep(5.milliseconds) }
        held = item.not_nil!
        String.new(held.raw).should_not contain("__gori_dom")
        if edit
          b.interceptor.forward(held.id, response("<p>mine").to_slice)
          b.answer[1].should eq("<p>mine")
          b.flow.row.advisory.to_s.should contain("it was edited at Intercept")
        else
          b.interceptor.forward(held.id)
          b.answer[1].should contain(b.hooks.script.tag)
        end
      end
    end
  end

  it "answers a report itself and stores it" do
    through(response(PAGE)) do |b|
      report = %({"e":[{"k":"innerHTML","f":"hash","v":"x","u":"http://#{b.host}/p","n":1}]})
      post = "POST %s HTTP/1.1\r\nHost: #{b.host}\r\nContent-Length: #{report.bytesize}\r\n\r\n#{report}"
      b.client << post % b.hooks.script.path
      b.answer[0].should start_with("HTTP/1.1 204 ")
      await_reports(b.hooks, 1)
      b.store.dom_events(Gori::Dom::Kind::Sink).map(&.page).should eq(["http://#{b.host}/p"])

      # Off, and with a token of an older session: swallowed, not stored.
      b.hooks.disable
      b.client << post % "/__gori_dom/#{"0" * 32}"
      b.answer[0].should start_with("HTTP/1.1 204 ")
      b.store.dom_event_count(Gori::Dom::Kind::Sink).should eq(1)
      b.heads.@queue.not_nil!.should be_empty
      b.store.count.should eq(0)

      b.get[1].should eq(PAGE)
    end
  end
end
