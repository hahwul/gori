require "../support/unit"
require "../../src/gori/authorize/refusal"

private alias Refusal = Gori::Authorize::Refusal

private def code(body : String) : String?
  Refusal.stated_code(JSON.parse(body).as_h)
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
    end
  end

  describe ".denies?" do
    it "knows a sentence that turns somebody away, wherever its lines break" do
      {"Access denied", "ACCESS IS DENIED.", "You do not have\n   permission to view this", "You don’t have access", "Forbidden",
       "Acme\n403 Forbidden\n", "You are not authorized to see this", "Not allowed", "Unauthorized access", "Login required",
       "Please sign in to continue", "You must be logged in", "Your session has expired", "Invalid access token", "token expired",
       "접근 권한이 없습니다.", "로그인이 필요한 서비스입니다.", "로그인 후 이용해 주세요", "세션이 만료되었습니다", "アクセス権限がありません",
       "ログインしてください", "没有权限访问", "请先登录", "權限不足", "Accès refusé", "Zugriff verweigert", "No tiene permiso, señor"}.each do |text|
        Refusal.denies?(text).should be_true, text
      end
    end

    it "leaves a page alone that has the words" do
      {"Sign in", "Log in to follow", "Permissions", "Access rights are managed under Settings", "Forbidden City tours", "My sessions",
       "Create an access token", "This room is not for hire", "로그인", "권한 관리", "접근 이력", "Dashboard", ""}.each do |text|
        Refusal.denies?(text).should be_false, text
      end
    end
  end

  it "tells a page that asks for more to edit it from one that is refused" do
    article = "Minutes of the board. " * 40
    Refusal.turns_away?("#{article}Please log in to comment.").should be_false
    Refusal.turns_away?("#{article}You do not have permission to edit this record.").should be_false
    Refusal.turns_away?("#{article}댓글을 쓰려면 로그인이 필요합니다.").should be_false
    Refusal.turns_away?("#{article}You do not have permission to view this record.").should be_true
    # All there is to say.
    Refusal.turns_away?("You do not have permission to edit this record.").should be_true
    Refusal.turns_away?("수정 권한이 없습니다.").should be_true
    Refusal.turns_away?(article).should be_false
  end

  it "knows when something was done" do
    {"Password changed.", "Successfully saved", "저장되었습니다.", "처리가 완료 되었습니다", "保存しました",
     "비밀번호가 초기화되었습니다. 다시 로그인해 주세요.", "密码已修改，请重新登录", "Email verified. Please log in.", "All sessions were revoked"}.each { |text| Refusal.carried_out?(text).should be_true, text }
    {"Access denied", "저장 권한이 없습니다", "Please log in", "Unsuccessful",
     "Your changes were not saved", "Your email must first be verified", "It wasn't updated", "승인된 사용자만 접근할 수 있습니다", "Account locked", "완료되지 않았습니다"}.each { |text| Refusal.carried_out?(text).should be_false, text }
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
      shell?(%(<html><div id=__nuxt></div><script>window.__NUXT__={data:[{order:{id:77}}]}</script>#{load}</html>)).should be_false
      shell?(%(<html><div id=__nuxt></div><script>window.__NUXT__={data:[],state:{}}</script>#{load}</html>)).should be_true
      shell?(%({"a":1})).should be_false
    end

    it "answers for markup that never closes" do
      shell?("<script>" * 8000).should be_false
      shell?("<!--" * 8000).should be_false
      shell?("<html><div").should be_false
      shell?("<html><script>window.__NUXT__={data:[{n:'\xb1\xe8'}]}</script><script src=/a.js></script></html>").should be_false
    end
  end
end
