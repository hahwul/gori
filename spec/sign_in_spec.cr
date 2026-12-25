require "./support/unit"
require "../src/gori/sign_in"

private alias SignIn = Gori::SignIn

describe Gori::SignIn do
  it "names a sign-in path by any of its segments" do
    {"/login", "/x/Sign-In/step", "/login.aspx", "/auth/dashboard"}.each { |path| SignIn.path?(path).should be_true }
    {"/", "", "/dashboard", "/relogin", "/blog/how-to-login"}.each { |path| SignIn.path?(path).should be_false }
  end

  it "counts an ambiguous name only at the end of the path" do
    {"/login/step", "/oauth2/authorize", "/protocol/auth/", "/403", "/error/403", "/sessions", "/member/loginForm.do",
     "/relogin", "/sessionExpired.jsp", "/session-timeout"}.each { |path| SignIn.page?(path).should be_true }
    {"/", "/auth/dashboard", "/sessions/42", "/oauth/callback", "/orders/403", "/account/sessions",
     "/blog/how-to-login", "/login-history", "/logins/42", "/\xff\xfe"}.each { |path| SignIn.page?(path).should be_false }
  end
end
