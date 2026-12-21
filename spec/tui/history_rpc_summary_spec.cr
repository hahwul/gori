require "../spec_helper"
require "../support/memory_backend"

include Gori::Tui

private def rpc_history_screen(store : Gori::Store, request_head : String, response_head : String,
                               response_body : Bytes, status = 200) : MemoryBackend
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: "api.test", port: 443,
    method: "POST", target: "/svc/M", http_version: "HTTP/1.1",
    head: request_head.to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: status, head: response_head.to_slice, body: response_body))
  view = HistoryView.new
  view.reload(store)
  view.open_detail_id(id, store).should be_true
  backend = MemoryBackend.new(160, 24)
  view.render_detail(Screen.new(backend), Rect.new(0, 0, 160, 24))
  backend
end

describe "HistoryView RPC outcome" do
  it "shows a grpc-web-text failure from the in-body trailer, even with HTTP 200" do
    with_store do |store|
      grpc = Gori::Proxy::H2::Grpc
      framed = grpc.frame(false, "grpc-status: 7\r\n".to_slice, trailer: true)
      request = "POST /svc/M HTTP/1.1\r\ncontent-type: application/grpc-web-text\r\n\r\n"
      response = "HTTP/1.1 200 OK\r\ncontent-type: application/grpc-web-text\r\n\r\n"
      screen = rpc_history_screen(store, request, response, Base64.strict_encode(framed).to_slice)
      screen.contains?("gRPC-Web text · 7 PERMISSION_DENIED").should be_true
    end
  end

  it "shows a Connect stream error from its end-stream message" do
    with_store do |store|
      grpc = Gori::Proxy::H2::Grpc
      body = grpc.frame(false, %({"error":{"code":"permission_denied"}}).to_slice)
      body[0] = 0x02_u8
      request = "POST /svc/M HTTP/1.1\r\ncontent-type: application/connect+json\r\n\r\n"
      response = "HTTP/1.1 200 OK\r\ncontent-type: application/connect+json\r\n\r\n"
      screen = rpc_history_screen(store, request, response, body)
      screen.contains?("Connect stream · permission_denied").should be_true
    end
  end

  it "leaves an unfinished Connect stream's outcome unknown" do
    with_store do |store|
      request = "POST /svc/M HTTP/1.1\r\ncontent-type: application/connect+json\r\n\r\n"
      response = "HTTP/1.1 200 OK\r\ncontent-type: application/connect+json\r\n\r\n"
      body = Gori::Proxy::H2::Grpc.frame(false, %({"id":7}).to_slice)
      screen = rpc_history_screen(store, request, response, body)
      screen.contains?("Connect stream · outcome unknown").should be_true
      screen.contains?("Connect stream · OK").should be_false
    end
  end

  it "identifies a Connect unary JSON error while ordinary JSON stays unlabelled" do
    with_store do |store|
      request = "POST /svc/M HTTP/1.1\r\ncontent-type: application/json\r\nconnect-protocol-version: 1\r\n\r\n"
      response = "HTTP/1.1 403 Forbidden\r\ncontent-type: application/json\r\n\r\n"
      screen = rpc_history_screen(store, request, response,
        %({"code":"permission_denied","message":"no access"}).to_slice, 403)
      screen.contains?("Connect unary · permission_denied").should be_true
    end
    with_store do |store|
      request = "POST /svc/M HTTP/1.1\r\ncontent-type: application/json\r\n\r\n"
      response = "HTTP/1.1 403 Forbidden\r\ncontent-type: application/json\r\n\r\n"
      screen = rpc_history_screen(store, request, response, %({"code":"permission_denied"}).to_slice, 403)
      screen.contains?("Connect unary").should be_false
    end
  end

  it "escapes an invalid Connect error code before drawing it" do
    with_store do |store|
      request = "POST /svc/M HTTP/1.1\r\ncontent-type: application/json\r\nconnect-protocol-version: 1\r\n\r\n"
      response = "HTTP/1.1 403 Forbidden\r\ncontent-type: application/json\r\n\r\n"
      screen = rpc_history_screen(store, request, response, %({"code":"bad\\u001bcode"}).to_slice, 403)
      screen.contains?("bad\\u001bcode").should be_true
      screen.contains?("\e").should be_false
    end
  end
end
