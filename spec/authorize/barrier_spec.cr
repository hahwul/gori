require "../spec_helper"
require "../../src/gori/authorize/barrier"

private alias Barrier = Gori::Authorize::Barrier

private def barrier(status : Int32, body : String = "", header = "X-A: 1") : String?
  Barrier.of(status, "HTTP/1.1 #{status} X\r\n#{header}\r\n\r\n".to_slice, body.empty? ? nil : body.to_slice)
end

describe Gori::Authorize::Barrier do
  it "names a bot check by its header or its page" do
    barrier(403, header: "Cf-Mitigated: challenge").not_nil!.should contain("Cloudflare")
    barrier(202, header: "x-amzn-waf-action: challenge").not_nil!.should contain("AWS WAF")
    barrier(403, %(<script src="https://ct.captcha-delivery.com/c.js">)).not_nil!.should contain("DataDome")
    barrier(403, "Access Denied https&#58;&#47;&#47;errors&#46;edgesuite&#46;net&#47;18").not_nil!.should contain("Akamai")
    barrier(429, %(<div class="g-recaptcha"></div>)).not_nil!.should contain("captcha")
    barrier(200, "<html>The requested URL was rejected. Please consult with your administrator.</html>").not_nil!.should contain("F5")
  end

  it "reads a page that is served as a page, whatever scripts it loads" do
    barrier(200, %(<html><script src="/cdn-cgi/challenge-platform/x.js"></script><div class="g-recaptcha"></div></html>)).should be_nil
    barrier(404, %(<div class="g-recaptcha"></div>)).should be_nil
    # What a CDN adds to every page, and a check that is only a part of one.
    barrier(403, %(<h1>No</h1><script>a.src='/cdn-cgi/challenge-platform/scripts/jsd/main.js'</script>)).should be_nil
    barrier(403, %(<script src="/cdn-cgi/challenge-platform/h/b/orchestrate/chl_page/v1"></script>)).not_nil!.should contain("Cloudflare")
    barrier(401, %(<script src="/_Incapsula_Resource?SWJIYLWA=7"></script><h1>Unauthorized</h1>)).should be_nil
    barrier(403, %(<h1>Forbidden</h1><form class="g-recaptcha"></form>)).should be_nil
    barrier(401, %(<form><input name=u><input type=password name=p><div class="g-recaptcha"></div></form>)).should be_nil
    barrier(403, "Forbidden").should be_nil
    barrier(403).should be_nil
  end

  it "knows a refusal over a CSRF token from a page that carries one" do
    {"CSRF verification failed. Request aborted.", %({"message":"CSRF token mismatch."}), "ForbiddenError: invalid csrf token",
     "Invalid CSRF Token 'x' was found", "419 | Page Expired", "ActionController::InvalidAuthenticityToken: Can't verify CSRF token authenticity."}.each do |body|
      barrier(403, body).not_nil!.should contain("CSRF"), body
    end
    barrier(403, %(<html><meta name="csrf-token" content="b1"><h1>Forbidden</h1><p>You may not see this</p></html>)).should be_nil
    barrier(403, %(<form><input type=hidden name=_csrf value=x></form><p>error 403</p>)).should be_nil
    barrier(403, %({"csrfToken":"a81b","error":"forbidden"})).should be_nil
    barrier(401, %(<h1>Unauthorized</h1><script>window.app={csrfToken:"ab12",error:null}</script>)).should be_nil
    [%({"error":"CSRF_INVALID"}), %({"code":"InvalidCsrfToken"}), "CsrfTokenMismatch"].each { |body| barrier(403, body).not_nil!.should contain("CSRF"), body }
  end

  it "reads how a gRPC call ended" do
    head = ->(status : String) { "HTTP/2 200 \r\ncontent-type: application/grpc\r\n#{status}\r\n".to_slice }
    Barrier.grpc(head.call("grpc-status: 7\r\n"), nil).should eq({7, "answered gRPC status 7 (PERMISSION_DENIED)"})
    Barrier.grpc(head.call("grpc-status: 0\r\n"), nil).should be_nil
    Barrier.grpc(head.call(""), nil).should be_nil
  end
end
