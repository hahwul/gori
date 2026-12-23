require "../spec_helper"
require "../../src/gori/authorize/history_record"

private def exchange(name : String, verdict : Gori::Authorize::Verdict, *, error : String? = nil,
                     sent : Gori::Authorize::Trial::Exchange? = nil) : Gori::Authorize::Trial
  # A header line no parser would write: what is filed is what was sent.
  request = "GET /orders/7 HTTP/1.1\r\nHost: a.test\r\nX-Odd:  #{name}\t\r\n\r\n".to_slice
  head = error ? nil : "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 2\r\n\r\n".to_slice
  meta = Gori::Repeater::ExchangeMeta.of(error ? nil : 200, error ? nil : 2_i64, 1_000_i64, error)
  summary = Gori::Authorize::ResponseSummary.new(error ? nil : 200, 2_i64, 0_u64, error: error)
  Gori::Authorize::Trial.new(name, verdict.baseline?, meta, verdict, nil, summary, request, head, error ? nil : "ok".to_slice,
    exchange: sent)
end

private def seed_flow(store : Gori::Store) : Gori::Store::FlowDetail
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: "a.test", port: 8443, method: "GET", target: "/orders/1",
    http_version: "HTTP/1.1", head: "GET /orders/1 HTTP/1.1\r\nHost: a.test\r\n\r\n".to_slice, body: nil,
    source: Gori::FlowSource::Kind::Proxy))
  store.get_flow(id).not_nil!
end

describe Gori::Authorize::HistoryRecord do
  it "writes each identity's exchange as it was sent, in order, named by its identity" do
    with_store do |store|
      ids = Gori::Authorize::HistoryRecord.record(store, seed_flow(store),
        [exchange("bob", :same), exchange("alice", :baseline)], Gori::FlowSource::Surface::Tui)
      ids.size.should eq(2)
      rows = ids.map { |id| store.flow_row(id).not_nil! }
      rows.map(&.source_ref).should eq(["bob", "alice"])
      rows.map(&.source).should eq([Gori::FlowSource::Kind::Authorize] * 2)
      # The path that was asked for, not the capture's: an object id test changes it.
      rows.map(&.target).should eq(["/orders/7", "/orders/7"])
      rows.map { |row| {row.scheme, row.host, row.port} }.uniq!.should eq([{"https", "a.test", 8443}])
      detail = store.get_flow(ids.first).not_nil!
      String.new(detail.request_head).should contain("X-Odd:  bob\t\r\n")
      String.new(detail.response_body.not_nil!).should eq("ok")
    end
  end

  it "skips an identity that was not sent and keeps one that got no answer" do
    with_store do |store|
      ids = Gori::Authorize::HistoryRecord.record(store, seed_flow(store),
        [exchange("twin", :no_effect), exchange("down", :error, error: "connection refused")], Gori::FlowSource::Surface::Tui)
      ids.size.should eq(1)
      row = store.flow_row(ids.first).not_nil!
      row.source_ref.should eq("down")
      row.status.should eq(0) # how every failed send is filed
      store.get_flow(ids.first).not_nil!.error.should eq("connection refused")
    end
  end

  # The issue can be filed long after the run.
  it "files the time it was sent, a cut body as cut, and nothing gori refused to send" do
    with_store do |store|
      at = Time.utc(2026, 1, 2, 3, 4, 5)
      ids = Gori::Authorize::HistoryRecord.record(store, seed_flow(store), [
        exchange("bob", :same, sent: Gori::Authorize::Trial::Exchange.new(at, incomplete: true)),
        exchange("held", :error, error: "blocked by Sandbox", sent: Gori::Authorize::Trial::Exchange.new(at, refused: true)),
      ], Gori::FlowSource::Surface::Tui)
      ids.size.should eq(1)
      detail = store.get_flow(ids.first).not_nil!
      detail.row.source_ref.should eq("bob")
      detail.row.created_at.should eq(at.to_unix_ms * 1000)
      detail.row.state.error?.should be_true
      detail.error.should eq("upstream response body was incomplete")
      String.new(detail.response_body.not_nil!).should eq("ok")
    end
  end
end
