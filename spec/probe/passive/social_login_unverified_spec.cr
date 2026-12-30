require "../../spec_helper"
require "../../support/probe_harness"

private TOKEN  = "9f8a7c6d5e4b3a291807f6e5d4c3b2a1"
private SIGNED = %({"accessToken":"#{PROBE_JWT}","user":{"id":48213}})

private def logins(store, target : String, body : String, *, answer = SIGNED, headers = "", extra = "", status = 200)
  detail = probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nContent-Type: application/json\r\n#{extra}\r\n", status: status, content_type: "application/json", body: answer,
    target: target, method: "POST", req_body: body, req_headers: "Content-Type: application/json\r\nOrigin: https://acme.test\r\n#{headers}")
  probe_check(Gori::Probe::Passive::SocialLoginUnverified.new, detail).map(&.evidence)
end

describe Gori::Probe::Passive::SocialLoginUnverified do
  it "flags a social login that only says who it is, and names the fields" do
    with_store do |store|
      logins(store, "/api/auth/social", %({"provider":"google","providerId":"110248495921238986420","email":"bob@mail.test"})).should eq(["email and providerId only (provider=google)"])
      logins(store, "/user/login/kakao", %({"kakaoId":"3123456789","nickname":"Bob","fcmToken":"#{TOKEN}"}), answer: %({"token":"#{TOKEN}"})).should eq(["kakaoId only (kakao)"])
      logins(store, "/api/auth/google", %({"name":"Bob","email":"bob@mail.test","photo":"https://lh3.googleusercontent.com/a/x9"}), answer: "{}",
        extra: "Set-Cookie: access_token=#{PROBE_JWT}; HttpOnly\r\n").should eq(["email only (google)"])
    end
  end

  it "reads the operation of a GraphQL request, and WeChat's openid" do
    with_store do |store|
      mutation = %({"query":"mutation SocialLogin($input: X!) { socialLogin(input: $input) { token } }","variables":{"input":{"provider":"GOOGLE","email":"bob@mail.test","name":"Bob"}}})
      logins(store, "/graphql", mutation, answer: %({"data":{"socialLogin":{"token":"#{PROBE_JWT}"}}})).should eq(["email only (provider=GOOGLE)"])
      logins(store, "/api/user/wxlogin", %({"openid":"oUpF8uMuAJO"})).should eq(["openid only (wx)"])
    end
  end

  it "says nothing when something in the request could be the proof" do
    with_store do |store|
      [%("idToken":"#{PROBE_JWT}"), %("code":"4/0AbUR2VM"), %("credential":"x"), %("password":"hunter2"), %("otp":"482911"), %("hash":"#{TOKEN}"), %("fb":"EAABwzLixnjYBO1x2y3z4a5b6c7d8e9f0"),
       %("callback":"https://acme.test/cb?code=5"), %("signature":"a"), %("nonce":"5")].each do |proof|
        logins(store, "/api/auth/google", %({"email":"bob@mail.test",#{proof}})).should be_empty, proof
      end
      logins(store, "/api/auth/google", %({"email":"bob@mail.test","name":"Bob"}), headers: "Cookie: sid=#{TOKEN}\r\n").should be_empty
      logins(store, "/api/auth/google", %({"email":"bob@mail.test","name":"Bob"}), headers: "Authorization: Bearer #{TOKEN}\r\n").should be_empty
      logins(store, "/api/auth/google", %({"email":"bob@mail.test","name":"Bob","idToken":null}), headers: "Cookie: _ga=GA1.1.1.1\r\n").size.should eq(1)
    end
  end

  it "says nothing when it did not end in a login" do
    with_store do |store|
      { %({"url":"https://accounts.google.com/o/oauth2/v2/auth"}), %({"needSignUp":true,"token":"#{TOKEN}"}), %({"isNewUser":true,"token":"#{TOKEN}"}), %({"signupToken":"#{TOKEN}"}), %({"status":"otp_required","token":"#{TOKEN}"}) }.each do |answer|
        logins(store, "/api/auth/kakao", %({"kakaoId":"3123456789","email":"bob@mail.test"}), answer: answer).should be_empty, answer
      end
      logins(store, "/api/auth/kakao", %({"kakaoId":"3123456789"}), answer: "{}", extra: "Set-Cookie: __RequestVerificationToken=#{TOKEN}\r\n").should be_empty
      logins(store, "/api/auth/google", %({"email":"bob@mail.test","name":"Bob"}), status: 401).should be_empty
    end
  end

  it "says nothing of other requests" do
    with_store do |store|
      logins(store, "/api/subscribe", %({"email":"bob@mail.test","source":"google"})).should be_empty
      logins(store, "/api/auth/login", %({"email":"bob@mail.test"})).should be_empty
      logins(store, "/api/auth/google", %({"locale":"ko"})).should be_empty
      # Where to go on, and no login yet.
      logins(store, "/api/auth/google/start", %({"email":"bob@mail.test"})).should be_empty
      logins(store, "/oauth2/login", %({"email":"bob@mail.test"})).should be_empty
      [%("providerName":"google"), %("deviceName":"iPhone"), %("snsName":"google"), %("appName":"Acme")].each do |more|
        logins(store, "/api/auth/google/start", %({"email":"bob@mail.test",#{more}})).should be_empty, more
      end
      {"/api/events/google-day/register", "/api/queue/join", "/api/social/share", "/api/speech/token"}.each do |path|
        logins(store, path, %({"email":"bob@mail.test","name":"Bob","provider":"google","lineId":"48213"})).should be_empty, path
      end
      logins(store, "/api/auth/google", %({"email":"bob@mail.test","name":"Bob"}), headers: "User-Agent: PostmanRuntime/7.43\r\n").should be_empty
    end
  end
end
