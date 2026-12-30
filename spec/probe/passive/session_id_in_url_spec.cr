require "../../spec_helper"
require "../../support/probe_harness"

private def sid_dets(store, target : String)
  probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", target: target)
end

describe Gori::Probe::Passive::SessionIdInUrl do
  it "flags an ASP.NET cookieless session in its path segment" do
    with_store do |store|
      id = "lit3py55t21z5v55vlm25s55"
      ["/app/(S(#{id}))/Orders.aspx", "/(X(1)S(#{id}))/Default.aspx?x=1", "/(A(abc-1)S(#{id})F(zz))/a.aspx"].each do |t|
        found = sid_dets(store, t).select(&.code.==("session_id_in_url"))
        found.map(&.evidence).should eq(["asp.net_sessionid (path)"])
      end
      # OData keys and Angular matrix-like paths use parentheses too.
      ["/odata/Orders(5)", "/a/(S(short))/b.aspx", "/f/(S(#{id.upcase}))/x", "/x/S(#{id})/y"].each do |t|
        probe_codes_of(sid_dets(store, t)).should_not contain("session_id_in_url")
      end
    end
  end

  it "flags known framework session identifiers in the query" do
    with_store do |store|
      ["/app?JSESSIONID=0A1B2C3D", "/x?PHPSESSID=deadbeef", "/y?ASP.NET_SessionId=zz",
       "/z?ASPSESSIONIDSCASBQTC=qq", "/w?laravel_session=abc", "/p?CFID=9&CFTOKEN=8"].each do |t|
        probe_codes_of(sid_dets(store, t)).should contain("session_id_in_url")
      end
    end
  end

  it "records only the parameter name, never the value" do
    with_store do |store|
      det = sid_dets(store, "/app?JSESSIONID=SECRETVALUE123").find(&.code.==("session_id_in_url")).not_nil!
      det.evidence.should eq("jsessionid")
      det.evidence.not_nil!.should_not contain("SECRETVALUE123")
      det.severity.should eq(Gori::Store::Severity::Medium)
    end
  end

  it "leaves generic session names to secret_in_url (disjoint sets)" do
    with_store do |store|
      # `session`/`sessionid`/`sid` are secret_in_url's; this rule must not also fire on them.
      ["/x?session=1", "/x?sessionid=1", "/x?sid=1"].each do |t|
        probe_codes_of(sid_dets(store, t)).should_not contain("session_id_in_url")
      end
    end
  end

  it "does not flag ordinary parameters or a query-less URL" do
    with_store do |store|
      probe_codes_of(sid_dets(store, "/x?foo=bar&page=2")).should_not contain("session_id_in_url")
      probe_codes_of(sid_dets(store, "/x")).should_not contain("session_id_in_url")
    end
  end

  it "ignores empty and placeholder session identifiers" do
    with_store do |store|
      ["/x?JSESSIONID=", "/x?JSESSIONID=undefined", "/x;jsessionid=null?next=/"].each do |target|
        probe_codes_of(sid_dets(store, target)).should_not contain("session_id_in_url")
      end
    end
  end

  # Servlet URL rewriting carries the id as a `;jsessionid=` path parameter, never in the query.
  it "flags a session id carried as a path parameter" do
    with_store do |store|
      ["/shop/cart;jsessionid=0A1B2C3D", "/a;JSESSIONID=x?y=1", "/a;jsessionid=x/b"].each do |t|
        probe_codes_of(sid_dets(store, t)).should contain("session_id_in_url")
      end
      probe_codes_of(sid_dets(store, "/a;b")).should_not contain("session_id_in_url")
    end
  end

  it "reads a path parameter whose semicolon is escaped" do
    with_store do |store|
      {"/cart.do%3Bjsessionid=0A1B2C3D4E5F6071" => 1, "/cart.do%3bjsessionid=0A1B2C3D4E5F6071" => 1, "/a%3Bv=1" => 0}.each do |target, count|
        probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n", target: target, body: "x").count(&.code.==("session_id_in_url")).should eq(count), target
      end
    end
  end
end
