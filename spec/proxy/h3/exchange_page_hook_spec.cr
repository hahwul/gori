require "../../spec_helper"

{% skip_file if flag?(:without_http3) %}

require "../../support/h3_proxy_rig"
require "../../support/dom_reports"

# The DOM hooks over HTTP/3, with a real client and origin on either side.

private alias Field = Gori::Proxy::H3::Qpack::Field

private PAGE = "<!doctype html><html><head><title>t</title></head><body>hi</body></html>"

describe "H3::Exchange DOM hooks" do
  it "serves the page with the script, records the origin's own, and answers the report itself" do
    H3ProxyRig.with_project do |rules, ic, scope, store|
      scope.add("include", "host", H3ProxyRig::SNI)
      hooks = Gori::Dom::Hooks.new(scope, store)
      hooks.enable.should be_true
      rules.page_hook = hooks
      H3ProxyRig.with_rig(rules: rules, interceptor: ic) do |rig, origin|
        origin.on do |_req, stream|
          stream.write_headers([Field.new(":status", "200"), Field.new("content-type", "text/html; charset=utf-8"),
                                Field.new("content-length", PAGE.bytesize.to_s),
                                Field.new("content-security-policy", "script-src 'self'")])
          stream.write_data(PAGE.to_slice)
          stream.finish
        end
        conn = rig.dial
        ask = H3ProxyRig.get("/p") + [Field.new("sec-fetch-dest", "document"), Field.new("accept-encoding", "gzip")]
        got = H3ProxyRig.exchange(conn, ask)
        got.body.should contain(hooks.script.tag)
        got["content-length"].should eq(got.body.bytesize.to_s)
        got["content-security-policy"].not_nil!.should contain(hooks.script.csp_hash)
        origin.requests.first["accept-encoding"].should eq("identity")

        rig.sink.await
        kept = rig.sink.responses.first
        String.new(kept.body.not_nil!).should eq(PAGE)
        String.new(kept.head).should_not contain(hooks.script.csp_hash)
        kept.advisory.not_nil!.should contain("DOM hooks were on")

        report = %({"e":[{"k":"innerHTML","f":"hash","v":"<b>","z":3,"s":"","u":"https://localhost/p#<b>","n":1}],"l":[]})
        H3ProxyRig.exchange(conn, H3ProxyRig.get(hooks.script.path, method: "POST"), report).status.should eq("204")
        await_reports(hooks, 1)
        store.dom_event_count(Gori::Dom::Kind::Sink).should eq(1)
        origin.requests.map(&.path).should eq(["/p"])
        rig.sink.requests.size.should eq(1)
        conn.close
      end
    end
  end
end
