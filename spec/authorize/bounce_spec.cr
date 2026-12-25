require "../support/unit"
require "../../src/gori/authorize/bounce"

private alias Bounce = Gori::Authorize::Bounce

private def read(body : String) : Bounce?
  Bounce.read(body.to_slice)
end

describe Gori::Authorize::Bounce do
  it "says where a page sends the browser" do
    read(%(<script>alert("Sign in first");location.href="/login.do";</script>)).not_nil!.target.should eq("/login.do")
    read(%(<html><head><title>Wait</title><script>window.location.replace('/auth');</script></head><body>Redirecting...</body></html>)).not_nil!.target.should eq("/auth")
    read(%(<html><head><META http-equiv="Refresh" content="0; URL='/sign-in?next=%2Fa'"></head></html>)).not_nil!.target.should eq("/sign-in?next=%2Fa")
    read(%(<script>var to = next(); top.location = to;</script>)).not_nil!.target.should be_nil
    read(%(<script>alert('no');history.back();</script>)).not_nil!.said.should contain("alert('no')")
    read(%(<script>alert('no');window.close();</script>)).should_not be_nil
  end

  it "knows a page that loads itself again" do
    read(%(<script>document.cookie="c=1";location.reload();</script>)).not_nil!.reload?.should be_true
    read(%(<html><meta http-equiv=refresh content="5"></html>)).not_nil!.reload?.should be_true
    read(%(<script>location.href="/a"</script>)).not_nil!.reload?.should be_false
  end

  it "does not run the functions of a page that nothing calls" do
    idle = %(<script>function goList(){ if (a) { location.href='/list.do'; } } const back = () => { history.back(); };) +
           %(btn.onclick = function(){ location.href='/b' }; $("#c").on("click", function(){ window.close(); });</script>)
    read("<html>#{idle}<p>Kim Minsu 7712</p></html>").should be_nil
    read(%(<script>function go(){ location.href='/login'; } go();</script>)).not_nil!.target.should eq("/login")
    read(%(<html><body onload="go()"><script>function go(){ location.href='/login'; }</script></html>)).not_nil!.target.should eq("/login")
    read(%(<script>window.onload = function(){ location.href='/login'; }</script>)).not_nil!.target.should eq("/login")
    read(%(<script>(function(){ location.href='/login'; })()</script>)).not_nil!.target.should eq("/login")
    read(%(<script>function 가(){}} function b(){ location.href='/x'</script>)).should be_nil
  end

  it "is not a page that is kept up to date" do
    read(%(<html><meta http-equiv=refresh content="30"><p>12 online</p></html>)).should be_nil
    read(%(<html><meta http-equiv=refresh content="1800;url=/logout"><p>Kim Minsu</p></html>)).should be_nil
  end

  it "knows a form that posts itself to an identity provider" do
    form = %(<form method=post action="https://idp.test/sso"><input type=hidden name="SAMLRequest" value="PHNhbWw"></form>)
    read(%(<html><body onload="document.forms[0].submit()">#{form}</body></html>)).not_nil!.sign_in?.should be_true
    read(%(<html><body>#{form}</body></html>)).should be_nil
  end

  it "is not a page with something to read, or data in its script" do
    leaves = %(<script>if (old) location.href="/unsupported"</script>)
    read("<html>#{leaves}<p>#{"Quarterly numbers for the board. " * 8}</p></html>").should be_nil
    read("<html>#{leaves}<img src=/qr.png></html>").should be_nil
    read("<html>#{leaves}<input name=ssn value=880101></html>").should be_nil
    read("<html>#{leaves}<input type=hidden name=a value=b></html>").should_not be_nil
    read("<html>#{leaves}<table><tr><td>1</table></html>").should be_nil
    read(%(<html><script>var me={"id":7};location.href="/home"</script></html>)).should be_nil
    read("<html><p>hello</p></html>").should be_nil
    read(%({"location":"/x"})).should be_nil
    read(leaves + " " * Bounce::MAX).should be_nil
    Bounce.read(nil).should be_nil
    Bounce.read("<script>location.href='/\xff'</script>".to_slice).should_not be_nil
  end
end
