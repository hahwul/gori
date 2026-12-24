require "../support/unit"
require "../../src/gori/authorize/refusal"

private alias Refusal = Gori::Authorize::Refusal

private def code(body : String) : String?
  Refusal.stated_code(body.to_slice)
end

private def shell?(body : String) : Bool
  Refusal.app_shell?(body.to_slice)
end

describe Gori::Authorize::Refusal do
  describe ".stated_code" do
    it "reads the code a JSON envelope refuses with" do
      code(%({"code":401,"msg":"login required"})).should eq("401")
      code(%({"success":false,"error":{"code":"access-denied"}})).should eq("ACCESS_DENIED")
      code(%({"status":"403","message":"no","data":{}})).should eq("403")
      code(%({"errors":[{"message":"no","extensions":{"code":"UNAUTHENTICATED"}}],"data":{"me":null}})).should eq("UNAUTHENTICATED")
    end

    it "leaves a record that only looks like one alone" do
      code(%({"code":403,"name":"Room 403"})).should be_nil
      code(%({"code":403,"title":"Room 403","description":"west wing"})).should be_nil
      code(%({"code":403,"success":true,"message":"found"})).should be_nil
      code(%({"id":7,"status":"unauthorized","description":"card payment"})).should be_nil
      code(%({"code":401,"message":"partial","data":{"secret":1}})).should be_nil
      code(%({"code":0,"message":"ok"})).should be_nil
      code(%([{"code":401,"message":"x"}])).should be_nil
      code(%({"code":401,"message")).should be_nil
      code(%({"code":401,"message":"#{"x" * Refusal::ENVELOPE_MAX}"})).should be_nil
    end
  end

  it "knows a sign-in form from one that sets a password" do
    form = ->(fields : String) { Refusal.sign_in_form?("<form>#{fields}</form>".to_slice) }
    form.call(%(<input name=u><input type="password">)).should be_true
    form.call(%(<input type=password name=new><input type=password name=again>)).should be_false
    form.call(%(<input name=q>)).should be_false
    Refusal.sign_in_form?(%({"html":"<input type=password>"}).to_slice).should be_false
    Refusal.sign_in_form?(nil).should be_false
  end

  describe ".app_shell?" do
    it "is a page with no text and no data that loads a script" do
      shell?(%(<!doctype html><html><head><title>Acme</title><!-- <b>v1</b> --><STYLE>a{}</STYLE></head><body>) +
             %(<noscript>Enable JavaScript to run this app, please.</noscript><div id="root">Loading…</div>) +
             %(<script src="/main.js"></script></body></html>)).should be_true
    end

    it "is not one that says or carries something" do
      load = %(<script src="/main.js"></script>)
      shell?(%(<html><p>Quarterly numbers for the board, not for release</p>#{load}</html>)).should be_false
      shell?(%(<html><div id=root></div><script>window.user={"name":"alice"}</script>#{load}</html>)).should be_false
      shell?(%(<html><div id=app data-page="{&quot;user&quot;:1}"></div>#{load}</html>)).should be_false
      shell?(%(<html><form>Email <input value="alice@acme.test"></form>#{load}</html>)).should be_false
      shell?(%(<html><img src="/qr/9f3a.png">#{load}</html>)).should be_false
      shell?(%(<html><div id=app data-email="alice@acme.test"></div>#{load}</html>)).should be_false
      shell?(%(<html><div id=app data-theme="dark"></div>#{load}</html>)).should be_true
      shell?(%(<html><div id=root></div></html>)).should be_false
      shell?(%({"a":1})).should be_false
    end

    it "answers for markup that never closes" do
      shell?("<script>" * 8000).should be_false
      shell?("<!--" * 8000).should be_false
      shell?("<html><div").should be_false
    end
  end
end
