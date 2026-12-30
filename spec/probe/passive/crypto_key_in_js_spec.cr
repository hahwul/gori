require "../../spec_helper"
require "../../support/probe_harness"

private KEY = "q8Zr2LwX9vTn" + "4KsB"

private def crypto(store, code : String, *, type = "application/javascript")
  detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n\r\n", content_type: type, body: code, target: "/app.js")
  probe_check(Gori::Probe::Passive::CryptoKeyInJs.new, detail).map(&.evidence)
end

describe Gori::Probe::Passive::CryptoKeyInJs do
  it "flags a literal key by the call and its length" do
    with_store do |store|
      { %(function sign(e){return CryptoJS.HmacSHA256(e+Date.now(),"#{KEY}").toString()})                             => "HmacSHA256: 16-character key",
       "x=(0,r.HmacSHA1)([a,\"b,c)\"].join(\",\"),'#{KEY}')"                                                         => "HmacSHA1: 16-character key",
       %(localStorage.x=a().AES.encrypt(JSON.stringify(e),"my-app-secret-key").toString())                           => "AES.encrypt: 17-character key",
       %(crypto.subtle.importKey("raw",(new TextEncoder).encode("#{KEY}"),{name:"HMAC",hash:"SHA-256"},!1,["sign"])) => "importKey: 16-character key",
       %(const h=n.createHmac("sha256","#{KEY}").update(b).digest("hex"))                                            => "createHmac: 16-character key",
       %(n.createDecipheriv("aes-128-cbc",Buffer.from("#{KEY}","utf8"),i))                                           => "createDecipheriv: 16-character key" }.each do |code, evidence|
        crypto(store, code).should eq([evidence]), code
      end
      crypto(store, %(<p>x</p><script>var s=CryptoJS.HmacSHA256(d,"#{KEY}")</script>), type: "text/html").size.should eq(1)
    end
  end

  it "knows how bundles write it" do
    with_store do |store|
      crypto(store, %(c().AES.decrypt(e,c().enc.Hex.parse("4be19c70d2a583f6"+"").x,{}))).should be_empty
      crypto(store, %(c().AES.decrypt(e,c().enc.Utf8.parse("#{KEY}"),{iv:c().enc.Hex.parse(t)}))).should eq(["AES.decrypt: 16-character key"])
      crypto(store, %(_.algo.HMAC.create(_.algo.SHA256,"#{KEY}"))).should eq(["HMAC.create: 16-character key"])
      crypto(store, %(crypto.subtle.importKey("raw",Uint8Array.from(atob("#{KEY}"),e=>e.charCodeAt(0)),"AES-GCM",!1,["decrypt"]))).should eq(["importKey: 16-character key"])
    end
  end

  it "finds the key in the variable of the same block" do
    with_store do |store|
      crypto(store, "function enc(t){\n  const secret = '#{KEY}'; // \u5341\u516d\u4f4d\n  const key = CryptoJS.enc.Utf8.parse(secret);\n  return CryptoJS.AES.encrypt(t, key).toString();\n}").size.should eq(1)
      {"for(const k of t)CryptoJS.AES.decrypt(e,k)", "const {k}=cfg;CryptoJS.AES.decrypt(e,k)", "try{}catch(k){CryptoJS.AES.decrypt(e,k)}"}.each do |use|
        crypto(store, %(const k="#{KEY}";function f(e,t){#{use}})).should be_empty, use
      end
      crypto(store, %(function f(w){var key="#{KEY}";key=CryptoJS.enc.Utf8.parse(key);return CryptoJS.AES.encrypt(w,key)})).size.should eq(1)
      crypto(store, %(const k=CryptoJS.enc.Utf8.parse("#{KEY}");e.pw=CryptoJS.AES.encrypt(t,k,{iv:k}).toString())).should eq(["AES.encrypt: 16-character key"])
      crypto(store, "function enc(t){\n  var key = CryptoJS.enc.Utf8.parse('#{KEY}');\n  var iv = CryptoJS.enc.Utf8.parse('0000000000000000');\n  return CryptoJS.AES.encrypt(t, key, {iv: iv}).toString();\n}").size.should eq(1)
      { %(var k="#{KEY}";function f(e,k){return CryptoJS.HmacSHA256(e,k)}), %(function a(){var k="#{KEY}"}function f(e){return CryptoJS.HmacSHA256(e,k)}),
       %(const k="#{KEY}";class e{sign(t,k){return CryptoJS.HmacSHA256(t,k)}}), %(const k="#{KEY}";const f=({body:t,key:k}={})=>CryptoJS.HmacSHA256(t,k);),
       %(var k="#{KEY}";function f(){let t=g(),[n,k]=h("");return CryptoJS.HmacSHA256(t,k)}), %(var k="#{KEY}";k+=u.token;CryptoJS.HmacSHA256(e,k)),
       %(let k="#{KEY}";function f(e){return CryptoJS.HmacSHA256(e,k)}function init(s){k=s}),
       %(var k="#{KEY}";k=cfg.key;CryptoJS.HmacSHA256(e,k)), %(o.k="#{KEY}";CryptoJS.HmacSHA256(e,k)) }.each do |code|
        crypto(store, code).should be_empty, code
      end
    end
  end

  it "leaves out public keys and reads on after a cut character" do
    with_store do |store|
      [%({name:"ECDSA",namedCurve:"P-256"}), %("Ed25519"), %({name:"X25519"}), "alg"].each do |use|
        crypto(store, %(crypto.subtle.importKey("raw",Uint8Array.from(atob("#{KEY}")),#{use},!1,["verify"]))).should be_empty, use
      end
      crypto(store, %(const i={name:"HMAC",hash:"SHA-256"};crypto.subtle.importKey("raw",l.encode("#{KEY}"),i,!1,["sign","verify"]))).size.should eq(1)
      crypto(store, %(importKey( "raw","\u{D55C}\u{AE00}\u{B85C} x","HMAC",1);CryptoJS.HmacSHA256(d,"#{KEY}"))).size.should eq(1)
    end
  end

  it "says nothing of samples, standards, vectors and placeholders" do
    with_store do |store|
      { %(var doc="CryptoJS.HmacSHA256(msg, '#{KEY}')"), %(// CryptoJS.HmacSHA256(msg, "#{KEY}")\nvar a=1), %(createHmac("sha512","Bitcoin seed").update(e)),
       %(CryptoJS.HmacSHA256(t,"WebAppData")), %(CryptoJS.HmacSHA256(t,"nip44-v2")), %(CryptoJS.HmacSHA256(t,"\#{ApiSigningKey}#")), %(CryptoJS.HmacSHA256("aws4_request",k)), %(CryptoJS.HmacSHA256(d,"AWS4"+secret)),
       %(CryptoJS.AES.encrypt(t,CryptoJS.enc.Utf8.parse(cfg.key),{iv:CryptoJS.enc.Utf8.parse("#{KEY}")})), %(CryptoJS.AES.encrypt(t,"your-secret-key-here-1")), %(CryptoJS.HmacSHA256(e,"__HMAC_SIGNING_KEY__")),
       %(CryptoJS.AES.encrypt(e,CryptoJS.enc.Hex.parse("2b7e151628aed2a6abf7158809cf4f3c"))), %(expect(CryptoJS.HmacSHA256("a","#{KEY}").toString()).toBe("0f")),
       %(CryptoJS.AES.encrypt("my message","secret key 123")), %(crypto.subtle.importKey("spki",enc.encode("#{KEY}"),{},!1,["verify"])),
       %(createHmac("sha256","fingerprint").update(x)), %(CryptoJS.SHA256("#{KEY}")), %(function f(e,t){return CryptoJS.HmacSHA256(e,t)}) }.each do |code|
        crypto(store, code).should be_empty, code
      end
    end
  end

  it "reads a formatted importKey and a default argument written for old browsers" do
    with_store do |store|
      call = %(crypto.subtle.importKey(\n            "%s",\n            new TextEncoder().encode("#{KEY}"),\n            {name:"HMAC",hash:"SHA-256"},\n            false,\n            ["sign"]\n);)
      crypto(store, call % "raw").should eq(["importKey: 16-character key"])
      crypto(store, call % "spki").should be_empty
      old = %(function f(e){var t=arguments.length>1&&void 0!==arguments[1]?arguments[1]:%s;return CryptoJS.AES.encrypt(e,t).toString()})
      crypto(store, old % %("#{KEY}")).should eq(["AES.encrypt: 16-character key"])
      crypto(store, old % "window.k").should be_empty
    end
  end

  it "counts the calls of a page over all of its scripts" do
    with_store do |store|
      call = %(<script>function f(e,k){return CryptoJS.AES.encrypt(e,k)}</script>)
      crypto(store, "<script>var a=1</script>" * 300 + %(<script>CryptoJS.AES.encrypt(m,"#{KEY}")</script>), type: "text/html").size.should eq(1)
      Time.measure { crypto(store, call * 3_500, type: "text/html").should be_empty }.should be < 400.milliseconds
    end
  end
end
