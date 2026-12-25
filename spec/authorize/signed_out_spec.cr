require "../spec_helper"
require "../../src/gori/authorize/signed_out"

private alias AZ = Gori::Authorize
private alias Result = Gori::Repeater::Result

private class Site < Gori::Fuzz::Backend
  def initialize(@answers : Hash(String, Result))
  end

  def origin : Gori::Fuzz::Origin
    Gori::Fuzz::Origin.new("https", "acme.test", 443)
  end

  def send(bytes : Bytes) : Result
    @answers[String.new(bytes)[/session=(\w+)/, 1]? || "nobody"]
  end
end

private def reply(status : Int32, body = "", header = "X-A: 1") : Result
  Result.new("HTTP/1.1 #{status} X\r\n#{header}\r\n\r\n".to_slice, body.to_slice, nil, 1_000_i64)
end

private WHO = [AZ::Identity.as_captured, AZ::Identity.new("low-priv", set_headers: [{"Cookie", "session=LOW"}]),
               AZ::Identity.new("anonymous", remove_headers: ["Cookie"])]
private PAGE  = "<html><h1>Orders</h1>#{(1..9).join { |i| "<li>#{5000 + i} lamp</li>" }}</html>"
private LOGIN = reply(302, header: "Location: /login")

private def target(low : Result, admin = reply(200, PAGE)) : AZ::Target
  site = Site.new({"ADMIN" => admin, "LOW" => low, "nobody" => LOGIN})
  row = Gori::Store::FlowRow.new(1_i64, 0_i64, "https", "GET", "acme.test", 443, "/orders", 200, 100_i64,
    Gori::Store::FlowState::Complete)
  flow = Gori::Store::FlowDetail.new(row, "HTTP/1.1", "GET /orders HTTP/1.1\r\nHost: acme.test\r\nCookie: session=ADMIN\r\n\r\n".to_slice,
    nil, "HTTP/1.1 200 X\r\n\r\n".to_slice, nil)
  AZ::Engine.new(->(_o : Gori::Fuzz::Origin, _h : Bool, _s : String?) { site.as(Gori::Fuzz::Backend) }).run(flow, WHO).not_nil!
end

private def tally(targets : Array(AZ::Target)) : AZ::SignedOut
  AZ::SignedOut.new(WHO).tap { |seen| targets.each { |t| seen.add(t) } }
end

describe Gori::Authorize::SignedOut do
  it "names an identity with a session that every answer asked to sign in" do
    asks = [LOGIN, reply(401), reply(200, "<form><input name=u><input type=password name=p></form>"),
            reply(200, %(<script>location.href="/login"</script>)), reply(200, %({"code":401,"message":"x"})),
            reply(200, header: "grpc-status: 16")]
    seen = tally(asks.map { |low| target(low) })
    seen.names.should eq(["low-priv"])
    seen.note.not_nil!.should start_with("low-priv was asked to sign in on all 6 requests: its session may have expired")
  end

  it "says nothing once it was let in or refused by name, or after too few requests" do
    tally([LOGIN, LOGIN, LOGIN, reply(403)].map { |low| target(low) }).names.should be_empty
    tally([LOGIN, LOGIN, reply(200, PAGE), LOGIN, LOGIN, LOGIN].map { |low| target(low) }).names.should be_empty
    tally([LOGIN, LOGIN].map { |low| target(low) }).note.should be_nil
  end

  it "counts no request that the server was too busy for, or that the baseline did not get either" do
    denied = target(LOGIN, admin: reply(403))
    tally([denied] * 4).names.should be_empty
    tally([target(LOGIN), target(reply(503)), target(LOGIN), target(LOGIN)]).names.should eq(["low-priv"])
  end
end
