require "../../spec_helper"
require "../../support/probe_harness"

private def js(store, code : String, target = "/app.js") : Array(String)
  probe_codes_of(probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/javascript\r\n\r\n",
    content_type: "application/javascript", body: code, target: target))
end

# How a handler of `e` with this body is rated.
private def rated(store, body : String, front = "") : Array(Gori::Store::Severity)
  probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/javascript\r\n\r\n", content_type: "application/javascript", target: "/app.js",
    body: "#{front}window.addEventListener(\"message\",e=>{#{body}});").select(&.code.==("postmessage_no_origin")).map(&.severity)
end

private def messages(store, code : String) : Array(String)
  js(store, code).select(&.starts_with?("postmessage"))
end

describe Gori::Probe::Passive::PostMessage do
  it "reads the handler forms a minifier writes" do
    with_store do |store|
      {
        %q(window.addEventListener("message",e=>{run(e.data)});),
        %q(window.addEventListener("message",async e=>{run(e.data)});),
        %q(window.addEventListener("message",(e)=>run(e.data));),
        %q(window.addEventListener("message",e=>run(e.data));),
        %q(window.onmessage=e=>{run(e.data)};),
        %q(window.addEventListener("message",e=>{let{type:t}=e.data;go(e,t)});),
        # Terser wraps a callback in parentheses.
        %q(window.addEventListener("message",(e=>{run(e.data)}));),
        %q(window.addEventListener("message",(function(e){run(e.data)}),!1);),
        %q(window.onmessage=((e)=>{run(e.data)});),
        # Not a verdict on the event.
        %q(window.addEventListener("message",function(e){if(isObject(e.data))run(e.data)});),
        %q(window.addEventListener("message",function(e){if(isString(e))return;run(e.data)});),
        %q(window.addEventListener("message",function(e){if(!e||Array.isArray(e))return;run(e.data)});),
        # Nor is writing it to the log.
        %q(window.addEventListener("message",e=>{console.log("from",e.origin);run(e.data)});),
      }.each { |code| js(store, code).should contain("postmessage_no_origin"), code }
    end
  end

  it "judges a handler that only hands the event on by the function it hands it to" do
    with_store do |store|
      {
        # A method of the same script, however it is written.
        %q(class A{init(){window.addEventListener("message",e=>this.onMessage(e))}onMessage(e){run(e.data)}}),
        %q(class A{init(){window.addEventListener("message",e=>{this.onMessage(e)})}onMessage=(e)=>{run(e.data)}}),
        %q(var a={init(){window.addEventListener("message",e=>{return a.onMessage(e);})},onMessage:function(t){run(t.data)}};),
        %q(function B(){window.addEventListener("message",e=>this.go(e,1))}B.prototype.go=async function(e,n){run(e.data)};),
        # A function close by.
        %q(function run(e){el.innerHTML=e.data}window.addEventListener("message",function(e){run(e)});),
      }.each { |code| js(store, code).should contain("postmessage_no_origin"), code }
      {
        %q(class A{init(){window.addEventListener("message",e=>{this.onMessage(e)})}onMessage(e){if(e.origin!==T)return;run(e.data)}}),
        %q(function run(e){if(e.origin===T)el.innerHTML=e.data}window.addEventListener("message",function(e){run(e)});),
        # Not in the script, or in it twice: which function decides is not known.
        %q(window.addEventListener("message",function(e){run(e)});),
        %q(window.addEventListener("message",e=>{bus.emit("message",e)});),
        %q(class A{init(){window.addEventListener("message",e=>this.on(e))}on(e){run(e.data)}}class B{on(e){run(e.data)}}),
        # One that never reads the message.
        %q(class A{init(){window.addEventListener("message",e=>this.on(e))}on(e){this.last=Date.now()}}),
      }.each { |code| js(store, code).should_not contain("postmessage_no_origin"), code }
      # The log decides nothing, and takes nothing on.
      js(store, %q(window.addEventListener("message",e=>{console.log(e);run(e)});function run(e){el.innerHTML=e.data})).should contain("postmessage_no_origin")
      js(store, %q(window.addEventListener("message",e=>{console.log(e)});)).should_not contain("postmessage_no_origin")
    end
  end

  it "reads the shorter ways to register one, and an optional chain in its check" do
    with_store do |store|
      {
        %q(window.addEventListener?.("message",e=>{run(e.data)});),
        %q($(window).on("message onmessage",function(e){run(e.originalEvent.data)});),
        # What the message says of itself, not where it came from.
        %q(window.addEventListener("message",e=>{"acme"===e?.data?.origin&&run(e.data)});),
        %q(window.addEventListener("message",e=>{if(e.data?.source==="acme")run(e.data)});),
      }.each { |code| js(store, code).should contain("postmessage_no_origin"), code }
      js(store, %q(window.addEventListener?.("message",e=>{if(e?.origin!==T)return;run(e.data)});)).should_not contain("postmessage_no_origin")
    end
  end

  it "takes the handler of a consent stub for what it is, by the names beside it" do
    with_store do |store|
      stub = %q(window.addEventListener("message",(function(e){var n={};try{n=JSON.parse(e.data)}catch(t){}var i=n[r];i&&o[i.callId](i.returnValue)}),!1))
      js(store, "function g(r,o){#{stub}}g(\"__tcfapiReturn\",{});").should_not contain("postmessage_no_origin")
      js(store, "function g(r,o){#{stub}}g(\"reply\",{});").should contain("postmessage_no_origin")
    end
  end

  it "flags a look-alike check on the origin's host" do
    with_store do |store|
      {
        %q(window.addEventListener("message",e=>{if(new URL(e.origin).hostname.endsWith("acme.com"))run(e.data)});),
        %q(window.addEventListener("message",e=>{if(e.origin.toLowerCase().indexOf("acme.com")>-1)run(e.data)});),
      }.each { |code| js(store, code).should contain("postmessage_weak_origin"), code }
      # No public host ends in that.
      js(store, %q(window.addEventListener("message",e=>{if(new URL(e.origin).hostname.endsWith("localhost"))run(e.data)});))
        .should_not contain("postmessage_weak_origin")
      js(store, %q(window.addEventListener("message",e=>{if(new URL(e.origin).hostname.endsWith(".acme.com"))run(e.data)});))
        .should_not contain("postmessage_weak_origin")
    end
  end

  it "stays silent when an arrow handler checks the sender or only hands the event on" do
    with_store do |store|
      {
        %q(window.addEventListener("message",e=>{if(e.origin!==T)return;run(e.data)});),
        %q(window.addEventListener("message",e=>e.origin===T&&run(e.data));),
        %q(window.addEventListener("message",e=>this.onMessage(e));),
        %q(window.addEventListener("message",(e)=>handler.call(this,e));),
        %q(window.addEventListener("message",onMessage);),
        %q(ws.onmessage=e=>{run(e.data)};),
        %q(window.onmessage=handler;var f=(e)=>{run(e.data)};),
        %q(window.addEventListener("message",(e=>this.onMessage(e)));),
        %q(window.addEventListener("message",e=>{console.log(e.origin);if(e.origin!==T)return;run(e.data)});),
        # A reply that only that sender gets.
        %q(window.addEventListener("message",e=>{if(e.data==="ping")e.source.postMessage("pong",e.origin)});),
        # A function elsewhere decides.
        %q(window.addEventListener("message",function(e){if(isCalendlyEvent(e)){run(e.data)}});),
        %q(window.addEventListener("message",e=>{if(!trusted(e))return;run(e.data)});),
        %q(window.addEventListener("message",e=>{ours(e)&&run(e.data)});),
        # Text: the source of a worker.
        %q(new Worker(URL.createObjectURL(new Blob(['onmessage=async({data:e})=>{for(const t of e)await fetch(t)};'])));),
      }.each { |code| js(store, code).should_not contain("postmessage_no_origin"), code }
    end
  end

  it "knows a worker that never answers by its file name" do
    with_store do |store|
      code = %q(globalThis.onmessage=e=>D.handleMessage(e.data);)
      js(store, code, "/assets/confetti-worker-Ckb58CUs.js?v=2").should_not contain("postmessage_no_origin")
      js(store, code, "/assets/app.js?from=worker").should contain("postmessage_no_origin")
      js(store, "window." + code.lchop("globalThis."), "/worker-ui.js").should contain("postmessage_no_origin")
    end
  end

  it "reads a wildcard call spread over lines, with a trailing comma or an options object" do
    with_store do |store|
      {
        "window.parent.postMessage({\n  type: \"token\",\n  token: t\n}, \"*\");",
        "window.parent.postMessage(\n  { type: t, note: \"a) b\" },\n  \"*\",\n);",
        %q(w.postMessage(m,{targetOrigin:"*"});),
        %q(w.postMessage(JSON.stringify({a:t}),"*");),
        %q(f.contentWindow.postMessage({token:t},"*",[c.port2]);),
        %q(f.contentWindow.postMessage({token:t},cfg.origin||"*");),
        %q(f.contentWindow.postMessage({token:t},o&&"null"!==o?o:"*");),
        %q(window.parent.postMessage?.({token:t},"*");),
        %q(w.addEventListener("load",go);w.postMessage(m,"*");),
        # Another window, whatever its last name is.
        %q(parent.window.postMessage(t,"*");),
        %q(top.window.postMessage({t:token},"*");),
        %q(parent.addEventListener("message",h);parent.postMessage(token,"*");),
        # A minifier gives two windows of two functions one name.
        %q(function a(e,t){e.addEventListener("message",t)}function b(e,t){e.postMessage(t,"*")}),
        %q(var e=new Worker("w.js");e.onmessage=h;function r(e){e.postMessage({token:k},"*")}r(parent);),
      }.each { |code| js(store, code).should contain("postmessage_wildcard"), code }
    end
  end

  it "does not take a `*` of another call for the target origin" do
    with_store do |store|
      {
        %q(w.postMessage(m,"https://a.test");log("a","*");),
        "w.postMessage(m, o)\nfoo(1, \"*\")",
        %q(w.postMessage(m,{targetOrigin:"https://a.test"}),x("*");),
        "w.postMessage(\"a, \\\"*\\\")\",o);",
        %q(w.postMessage({a:1,glob:"*"});),
        # The window's own messages: a scheduler, a `setImmediate` shim.
        %q(window.postMessage({type:"READY"},"*");),
        %q(const O=globalThis;O.addEventListener("message",t=>{run(t.data)});O.postMessage({id:n},"*");),
        %q(!function(e){e.attachEvent("onmessage",n),r=function(n){e.postMessage(t+n,"*")}}(window);),
      }.each { |code| js(store, code).should_not contain("postmessage_wildcard"), code }
    end
  end

  it "judges a handler after a template interpolation that holds a regex literal" do
    with_store do |store|
      js(store, %q(const a=`<a title="${s.replace(/"/g,'&quot;')}">`;window.addEventListener("message",(e)=>{run(e.data)});))
        .should contain("postmessage_no_origin")
    end
  end

  it "knows a sender check however the handler spells it" do
    with_store do |store|
      {
        %q(window.addEventListener("message",function(e){if(e["origin"]!==o)return;run(e.data)});),
        %q(window.addEventListener("message",e=>{const{origin:o,data:{type:t}}=e;if(!n(o))return;run(t)});),
        %q(window.addEventListener("message",e=>{const{data:{type:t},origin:o}=e;if(o!==i)return;run(t)});),
        %q(window.addEventListener("message",function(e){var t=e.source;t!==window&&null!==t||"process-tick"!==e.data||n.shift()()},!0);),
        %q(window.addEventListener("message",t=>{if(!J(e.trustedHosts,t))return;let{data:i}=t;run(i)});),
        # The consent frameworks' own protocol, open to any frame.
        %q(window.addEventListener("message",function(e){var t=JSON.parse(e.data);if(t.__tcfapiReturn){n[t.__tcfapiReturn.callId]()}},!1);),
      }.each { |code| js(store, code).should_not contain("postmessage_no_origin"), code }
      {
        # The sender's own claim, the page's own origin, and code after the handler.
        %q(window.addEventListener("message",e=>{if(e.data.origin==="x")run(e.data)});),
        %q(window.addEventListener("message",e=>{run(e.data,window.location.origin)});),
        %q(window.addEventListener("message",function(e){run(e.data)});function x(a){return a.origin===b}),
      }.each { |code| js(store, code).should contain("postmessage_no_origin"), code }
    end
  end

  it "judges a handler passed by name when its definition stands just before" do
    with_store do |store|
      {
        %q(function onMsg(e){el.innerHTML=e.data}window.addEventListener("message",onMsg,false);),
        %q(let t=e=>{"resize"===e.data.type&&n(e.data.height)};return window.addEventListener("message",t);),
        %q(const t=(0,r.useCallback)(e=>{n(e.data)},[]);window.addEventListener("message",t);),
        # The nearest one of that name.
        %q(var t=e=>{e.origin===o&&n(e.data)};function b(){var t=function(e){n(e.data)};window.addEventListener("message",t)}),
      }.each { |code| js(store, code).should contain("postmessage_no_origin"), code }
      {
        %q(function onMsg(e){if(e.origin!==o)return;run(e.data)}window.addEventListener("message",onMsg);),
        %q(function onMsg(e){if(!ok(e))return;run(e.data)}window.addEventListener("message",onMsg);),
        %q(function onMsg(e){run(e)}window.addEventListener("message",onMsg);),
        %q(function onMsg(e){run(e.data)}ws.addEventListener("message",onMsg);),
        %q(window.addEventListener("message",this.onMsg);),
      }.each { |code| js(store, code).should_not contain("postmessage_no_origin"), code }
    end
  end

  it "judges a method that is given by name, and a helper's and RxJS's listener" do
    with_store do |store|
      {
        %q(class A{mount(){window.addEventListener("message",this.onMessage.bind(this),!1)}onMessage(e){this.setState({html:e.data.html})}}),
        %q(var a={init(){window.addEventListener("message",$.proxy(this.onMsg,this))},onMsg:function(e){run(e.data)}};),
        %q((0,r.fromEvent)(window,"message").subscribe(e=>{run(e.data)});),
        %q(U.on(window,"message",function(e){run(e.data)});),
      }.each { |code| js(store, code).should contain("postmessage_no_origin"), code }
      {
        %q(class A{mount(){window.addEventListener("message",this.onMessage)}onMessage(e){if(e.origin!==o)return;run(e.data)}}),
        %q(class A{mount(){window.addEventListener("message",this.onMessage)}onMessage(e){if(!this.fromParent(e))return;run(e.data)}}),
        # Which of the two?
        %q(class A{mount(){window.addEventListener("message",this.onMessage)}onMessage(e){run(e.data)}}class B{onMessage(e){}}),
        %q((0,r.fromEvent)(window,"message").pipe(f(e=>e.origin===o)).subscribe(e=>{run(e.data)});),
        %q(U.on(socket,"message",function(e){run(e.data)});),
        # The browser's event out of Closure's, and a consent answer under names kept elsewhere.
        %q(_.L(window,"message",function(b){xw(a,b.h)},!1);),
        # Prebid's, whose other half is a default of the function around it.
        %q(function c({apiName:n,callbackArgs:i=["returnValue","success"]}){window.addEventListener("message",function(e){const r=t(e.data);r?.callId&&o[r.callId](...i.map(k=>r[k]))},!1)}),
        %q(var K="__tcfapi"+"Return";U.on(window,"message",function(e){var t=JSON.parse(e.data)[K],n=calls[t.callId];n(t.returnValue,t.success)});),
      }.each { |code| js(store, code).should_not contain("postmessage_no_origin"), code }
    end
  end

  it "knows the window under the name a script gives it" do
    with_store do |store|
      {
        %q(!function(w,d){w.addEventListener("message",function(e){run(e.data)},!1)}(window,document);),
        %q((function(d,w){w.addEventListener("message",function(e){run(e.data)})})(document,window);),
        %q(((w)=>{w.onmessage=e=>{run(e.data)}})(window);),
        %q(var w=window,d=document;w.addEventListener("message",function(e){run(e.data)});),
        %q($window.addEventListener("message",function(e){run(e.data)});),
        %q(class A{constructor(){this.win=window}start(){this.win.addEventListener("message",e=>{run(e.data)})}}),
        "var w = window\nw.addEventListener('message',function(e){run(e.data)})",
      }.each { |code| js(store, code).should contain("postmessage_no_origin"), code }
      {
        %q(!function(d,w){w.addEventListener("message",function(e){run(e.data)},!1)}(window,socket);),
        %q(!function(w){w.addEventListener("message",function(e){run(e.data)})}(new Worker(u));),
        %q(function listen(w){w.addEventListener("message",function(e){run(e.data)})}listen(port);),
        %q(var w=window.port;w.addEventListener("message",function(e){run(e.data)});),
        %q(function a(){var w=window;w.focus()}),
        %q(var e=window,c={e:s};c.e.addEventListener("message",function(e){run(e.data)});),
        # The name is a window in another function, or was one before.
        %q(function a(){var e=window;e.focus()}function b(){let e=new WebSocket(u);e.addEventListener("message",function(t){run(t.data)})}),
        %q(var w=window;w.focus();w=new Worker(u);w.addEventListener("message",function(e){run(e.data)});),
      }.each { |code| js(store, code).should_not contain("postmessage_no_origin"), code }
    end
  end

  it "does not take the origin an answer is sent to for a check" do
    with_store do |store|
      {
        %q(window.addEventListener("message",e=>{"getToken"===e.data.type&&e.source.postMessage({token:localStorage.getItem("token")},e.origin)});),
        %q(window.addEventListener("message",e=>{if(e.data.q)e.source.postMessage({r:run(e.data.q)},{targetOrigin:e.origin})});),
        %q(window.addEventListener("message",e=>{run(e.data);e.source.postMessage("ok",e.origin)});),
      }.each { |code| js(store, code).should contain("postmessage_no_origin"), code }
      {
        %q(window.addEventListener("message",e=>{"ping"===e.data&&e.source.postMessage("pong",e.origin)});),
        %q(window.addEventListener("message",function(e){if("ping"===e.data){e.source.postMessage({type:"pong"},e.origin)}});),
        %q(window.addEventListener("message",e=>{if(e.origin!==o)return;e.source.postMessage(run(e.data),e.origin)});),
      }.each { |code| js(store, code).should_not contain("postmessage_no_origin"), code }
      # A comment is blank here: a long one kept the rule from the listener behind it.
      asked = "window.addEventListener('message',function(e){//#{"x" * 600}\nif('ping'===e.data){#{" " * 600}e.source.postMessage('pong',e.origin)}});"
      js(store, asked).should_not contain("postmessage_no_origin")
      js(store, asked + "window.addEventListener('message',function(e){run(e.data)});").should contain("postmessage_no_origin")
    end
  end

  it "flags a check for the page's own name anywhere in the origin" do
    with_store do |store|
      # Behind the check, of an address the message names.
      js(store, %q(window.addEventListener("message",e=>{if(e.origin!==o)return;var u=new URL(e.data.href);u.origin.includes(h)&&run(u)});)).should_not contain("postmessage_weak_origin")
      {"u=new URL(e.origin)", "o=e.origin,u=new URL(o)", %q(u=document.createElement("a");u.href=e.origin)}.each do |set|
        js(store, %(window.addEventListener("message",e=>{var #{set};u.origin.includes(h)&&run(e.data)});)).should contain("postmessage_weak_origin"), set
      end
      {"u=new URL(e.data.href)", "{href:t}=e.data,u=new URL(t)"}.each do |set|
        js(store, %(window.addEventListener("message",e=>{var #{set};u.origin.includes(h)&&run(e.data)});)).should contain("postmessage_no_origin"), set
      end
      {"e.origin.indexOf(location.hostname)<0", "!e.origin.includes(window.location.host)", "!e.origin.endsWith(document.domain)", "e.origin.indexOf(cfg.domain)<0"}.each do |check|
        js(store, %(window.addEventListener("message",e=>{if(#{check})return;run(e.data)});)).should contain("postmessage_weak_origin"), check
      end
      {"!ALLOWED.includes(e.origin)", "!e.origin.endsWith(SUFFIX)", "!e.origin.startsWith(BASE)", "!cfg.origin.includes(e.origin)", "e.origin!==location.origin"}.each do |check|
        js(store, %(window.addEventListener("message",e=>{if(#{check})return;run(e.data)});)).should_not contain("postmessage_weak_origin"), check
      end
    end
  end

  it "tells a pattern or a part of the origin that a look-alike passes from one that holds" do
    with_store do |store|
      {
        # Real ones: a shop's test tag, a forum's login and a payment script.
        %q(e.origin.match(/.*www\.acme\.com/)) => true, %q(/(\.)?(acme|acmeb)\.(com|dev)/.test(e.origin)) => true, %q(/acme\.com$/.test(e.origin)) => true,
        %q(new RegExp("^https://.*acme\\.com$").test(e.origin)) => true, %q(/acme\.com$/.test(new URL(e.origin).hostname)) => true,
        %q(/^https:\/\/([a-z0-9-]+\.)*acme\.com$/.test(e.origin)) => false, %q(/^https:\/\/www\.acme\.com$/.test(e.origin)) => false,
        %q(new RegExp("^https://(.+\\.)?acme\\.com$").test(e.origin)) => false, %q(/(^|\.)acme\.com$/.test(new URL(e.origin).hostname)) => false,
      }.each do |check, weak|
        codes = messages(store, %(window.addEventListener("message",e=>{if(#{check}){run(e.data)}});))
        {check, codes}.should eq({check, weak ? ["postmessage_weak_origin"] : [] of String})
      end
    end
  end

  it "follows the origin under another name" do
    with_store do |store|
      {
        "var o=e.origin;if(o.indexOf('acme.com')>-1)" => true, "var o=e.origin;if(o==='https://acme.com')" => false,
        "var h=new URL(e.origin).hostname;if(h.endsWith('acme.com'))" => true, "var h=new URL(e.origin).hostname;if(h.endsWith('.acme.com'))" => false,
        "var u=new URL(e.origin);if(u.hostname.endsWith('acme.com'))" => true, "var u=new URL(e.origin);if(u.hostname==='acme.com')" => false,
        "const{hostname:h}=new URL(e.origin);if(h.endsWith('acme.com'))" => true, "const{hostname:h}=new URL(e.origin);if(h==='acme.com')" => false,
        "var o=e.origin;if(HOSTS.some(h=>o.includes(h)))" => true, "var o=e.origin;if(o.endsWith(location.hostname))" => true,
        # Another one in the same condition lets it in.
        "var o=e.origin;if(o===HOST||o.includes('acme.com'))" => true, "var o=e.origin;if(o!==HOST&&!o.includes('acme.com'))return;" => true,
        # No check of it, or one behind a check that holds.
        "var o=e.origin,p=o.indexOf('//'),h=o.substring(p+2);if(ALLOWED.indexOf(h)<0)return;" => false,
        "var h = new URL(e.origin).hostname, i = h.indexOf('.'); if (h.slice(i + 1) === 'acme.com')" => false,
        "var o=e.origin;if(!ALLOWED.includes(o))return;var s=o.includes('staging')?1:0;" => false,
        "var o = e.origin; if (o !== HOST) return; var s = o.includes('dev.acme.com') ? 1 : 0;" => false,
        "var o=e.origin;if(!trusted(o))return;if(/acme\\.com/.test(o))" => false,
        "if(e.source!==f.contentWindow)return;var o=e.origin;if(!o.includes('acme.com'))return;" => false,
        "if(e.origin!==location.origin)return;var {origin:o}=e.data;if(o.includes('acme.com'))" => false,
        "if(window.origin.match(/acme\\.com$/))x();if(e.origin!==location.origin)return;" => false,
        "if(/.*acme\\.com$/.test(cfg.origin))x();if(e.origin!==location.origin)return;" => false,
      }.each do |check, weak|
        codes = messages(store, %(window.addEventListener("message",function(e){#{check}{run(e.data)}});))
        {check, codes}.should eq({check, weak ? ["postmessage_weak_origin"] : [] of String})
      end
    end
  end

  it "knows a service worker by its code, its name or how the browser asked for it" do
    with_store do |store|
      code = %q(self.addEventListener("message",e=>{cache(e.data)});)
      js(store, code).should contain("postmessage_no_origin")
      js(store, code + "self.skipWaiting();").should_not contain("postmessage_no_origin")
      js(store, code + "self.clients.claim();").should_not contain("postmessage_no_origin")
      js(store, code + %q(var a="self.skipWaiting()";)).should contain("postmessage_no_origin")
      js(store, code, "/firebase-messaging-sw.js").should_not contain("postmessage_no_origin")
      js(store, code, "/swiper.js").should contain("postmessage_no_origin")
      ["Sec-Fetch-Dest: worker", "sec-fetch-dest: serviceworker", "Service-Worker: script"].each do |header|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: application/javascript\r\n\r\n",
          target: "/a.js", content_type: "application/javascript", body: code, req_headers: "#{header}\r\n")
        probe_check(Gori::Probe::Passive::PostMessage.new, detail).should be_empty, header
      end
    end
  end

  it "stays silent about a wildcard post that tells nothing, a consent request and an example" do
    with_store do |store|
      {
        %q(window.parent.postMessage("ready","*");),
        %q(window.parent.postMessage({type:"ready",v:2,ok:!0},"*");),
        %q(f.contentWindow.postMessage('{"event":"command","func":"pauseVideo","args":""}','*');),
        %q(f.contentWindow.postMessage(JSON.stringify({event:"command"}),"*");),
        %q(o={__tcfapiCall:{command:e,parameter:i,callId:s}};t.postMessage(o,"*");),
        %q(const t="window.parent.postMessage(token, '*')";),
      }.each { |code| js(store, code).should_not contain("postmessage_wildcard"), code }
      js(store, %q(window.parent.postMessage({type:"ready",id:u},"*");)).should contain("postmessage_wildcard")
      js(store, %q(window.parent.postMessage(`ready ${u}`,"*");)).should contain("postmessage_wildcard")
    end
  end

  it "does not take what the message says of its source for a check" do
    with_store do |store|
      {
        %q(window.addEventListener("message",function(e){if(e.data["source"]==="widget"){run(e.data)}});),
        %q(window.addEventListener("message",function(e){var d=JSON.parse(e.data);if(d["source"]==="widget"){run(d)}});),
        %q(window.addEventListener("message",function(e){var d=JSON.parse(e.data);if(d.source!=="widget")return;run(d)});),
        %q(window.addEventListener("message",function(e){var d=e.data,s=d.source;if(s==="widget"){run(d)}});),
        %q(window.addEventListener("message",function(e){const {data:{source,cmd}}=e;run(cmd)});),
        %q(window.addEventListener("message",function(e){const {source,cmd}=e.data;run(cmd)});),
        %q(window.addEventListener("message",function(e){debug&&console.log("msg",e)||0;run(e.data)});),
      }.each { |code| js(store, code).should contain("postmessage_no_origin"), code }
      {
        %q(window.addEventListener("message",function(e){if(e["source"]===f.contentWindow){run(e.data)}});),
        %q(window.addEventListener("message",function(e){var s=e.source;if(s!==parent)return;run(e.data)});),
        %q(window.addEventListener("message",function(e){const {data:{cmd},origin}=e;if(origin===o)run(cmd)});),
      }.each { |code| js(store, code).should_not contain("postmessage_no_origin"), code }
    end
  end

  it "does not take a page that manages a service worker for the worker" do
    with_store do |store|
      listen = %q(self.addEventListener("message",function(e){run(e.data)});)
      js(store, "var self=this;self.registration=r;#{listen}").should contain("postmessage_no_origin")
      js(store, "reg.waiting.skipWaiting();#{listen}").should contain("postmessage_no_origin")
      js(store, listen, "/home.sw.js").should contain("postmessage_no_origin")
      js(store, "self.skipWaiting();#{listen}").should_not contain("postmessage_no_origin")
      js(store, "self.registration.showNotification(t);#{listen}").should_not contain("postmessage_no_origin")
    end
  end

  it "judges a named handler only by the one definition in scope" do
    with_store do |store|
      listen = %q(window.addEventListener("message",h);)
      js(store, "#{listen}function h(e){run(e.data)}").should contain("postmessage_no_origin")
      js(store, "#{listen}function h(e){if(e.origin!==o)return;run(e.data)}").should_not contain("postmessage_no_origin")
      # Another scope's `h`, and one that a later `h` replaces.
      js(store, "(function(){function h(e){run(e.data)}})();#{listen}").should_not contain("postmessage_no_origin")
      js(store, "function h(e){run(e.data)}#{listen}function h(e){if(e.origin!==o)return}").should_not contain("postmessage_no_origin")
    end
  end

  it "flags a literal that a server wrote into the page, not one of a script file" do
    with_store do |store|
      page = ->(code : String) { probe_codes_of(probe_analyze_html(store, "<html><body><script>#{code}</script></body></html>")).includes?("postmessage_wildcard") }
      page.call(%q(window.opener.postMessage('authorization:github:success:{"token":"x"}',"*");)).should be_true
      page.call(%q(window.opener.postMessage({code:"4f2a",state:"9c"},"*");)).should be_true
      page.call(%q(window.opener.postMessage({"name":"bob@corp.test"},"*");)).should be_true
      page.call(%q(window.parent.postMessage({type:"ready",height:500},"*");)).should be_false
      page.call(%q(window.parent.postMessage("ready","*");)).should be_false
      js(store, %q(window.opener.postMessage({code:"cancelled"},"*");)).should_not contain("postmessage_wildcard")
    end
  end

  # Each of them held the proxy for 0.4 to 4 s.
  it "is through conditions and definitions written to be read again and again" do
    with_store do |store|
      handler = ->(condition : String) { "addEventListener('message',function(e){if(#{condition})x.innerHTML=e.data});" }
      listeners = (0..16).join { |i| "addEventListener('message',s#{i});" }
      {
        "#{listeners}s=async#{" " * 60_000}x=>;",
        handler.call("e.origin," * 14_000 + "e.origin"),
        handler.call("a" * 130_000 + ",e.origin" * 16),
        handler.call("e.origin#{" " * 60_000}x"),
        "p.postMessage(a,'*'#{" " * 100_000}x)",
        "onmessage=e=>{x.innerHTML=e.data;" * 8 + "e.origin==" * 16 + "\n" * 60_000 + "a}",
        "onmessage=e=>{x.innerHTML=e.data;" * 8 + "e.origin==" * 16 + "=/[" * 20_000 + "}",
        ("x=function #{"1" * 2600};" + "addEventListener('message',e=>onMsg(e));" * 32 + "x=function #{"1" * 3900};") * 10,
        "onmessage=e=>{" * 4_000 + "x.innerHTML=e.data",
      }.each do |code|
        Time.measure { js(store, code) }.should be < 1.second, code[0, 60]
      end
    end
  end

  it "flags an origin check that a host of the attacker's own passes" do
    with_store do |store|
      {
        %q(window.addEventListener("message",e=>{if(e.origin.indexOf("trusted.com")===-1)return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(!e.origin.includes("trusted.com"))return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(!e.origin?.startsWith("https://trusted.com"))return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(!e.origin.endsWith("trusted.com"))return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(!e.origin.match("trusted.com"))return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(!/^https:\/\/trusted\.com/.test(e.origin))return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(!/trusted\.com$/.test(e.origin))return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(!e.origin.match(/trusted\.com/))return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(!e.origin.match(/trusted\.com$/i))return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(!/^(?:http:|https:)/.test(e.origin))return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(!/(localhost:|127\.0\.0\.1:)/.test(e.origin))return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(e.origin.search(/^https:\/\/trusted\.com/)<0)return;run(e.data)});),
        %q(window.addEventListener("message",({origin,data})=>{if(!origin.includes("trusted.com"))return;run(data)});),
        %q(function onMsg(e){if(e.origin.indexOf("trusted.com")<0)return;run(e.data)}window.addEventListener("message",onMsg);),
      }.each do |code|
        codes = js(store, code)
        codes.should contain("postmessage_weak_origin"), code
        codes.should_not contain("postmessage_no_origin"), code
      end
    end
  end

  it "takes a whole origin, a list of them, a dotted suffix and an anchored pattern for a check" do
    with_store do |store|
      {
        %q(window.addEventListener("message",e=>{if(ALLOWED.indexOf(e.origin)===-1)return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(!A.includes(e.origin))return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(!e.origin.endsWith(".trusted.com"))return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(!e.origin.startsWith("https://trusted.com/"))return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(!e.origin.match("^https://trusted.com$"))return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(!/^https:\/\/([\w-]+\.)?trusted\.com$/.test(e.origin))return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(!/^https:\/\/trusted\.com(:\d+|$)/i.test(e.origin))return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(!/^https:\/\/trusted\.com(?:$|:)/.test(e.origin))return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(!e.origin.match(/^https:\/\/trusted\.com($|:)/))return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(!/\.trusted\.com$/.test(e.origin))return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(!/^https:\/\/trusted\.com$/.test(e.origin))return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(!/^https:\/\/trusted\.com$/.test(e.origin))return;el.innerHTML=e.data});),
        %q(window.addEventListener("message",e=>{if(!/^https?:\/\/trusted\.com$/i.test(e.origin))return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(!e.origin.match(/^https:\/\/([\w-]+\.)?trusted\.com$/))return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(!e.origin.match(/(^|\.)trusted\.com$/))return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(!e.origin.match(/^https:\/\/trusted\.com(:\d+|$)/))return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(e.origin!==T)return;if(location.origin.includes("staging"))log(e);run(e.data)});),
        %q(window.addEventListener("message",e=>{var h=e.origin.match(/^https?:\/\/([^\/:]+)/)[1];if(h!==T)return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(e.origin.match(/:\/\/([^\/]+)/)?.[1]!==T)return;run(e.data)});),
        %q(window.addEventListener("message",e=>{var h=(e.origin.match(/^https?:\/\/([^\/:]+)/)||[])[1];if(h!==T)return;run(e.data)});),
        %q(window.addEventListener("message",e=>{var m=e.origin.match(/^https?:\/\/([^\/:]+)/);if(!m||HOSTS.indexOf(m[1])<0)return;run(e.data)});),
        %q(window.addEventListener("message",e=>{const h=e.origin.match(/^https?:\/\/(?<host>[^\/:]+)/)?.groups.host;if(h!==T)return;run(e.data)});),
        %q(window.addEventListener("message",e=>{const [,h]=e.origin.match(/^https?:\/\/([^\/:]+)/)||[];if(h!==T)return;run(e.data)});),
        %q(window.addEventListener("message",e=>{if(e.origin.match(/^https?:\/\/([^\/:]+)/).at(1)!==T)return;run(e.data)});),
        # Nothing to do with a message.
        %q(if(url.origin.includes("trusted.com"))go();),
        # A socket has one peer.
        %q(ws.addEventListener("message",e=>{if(!e.origin.includes("trusted.com"))return;run(e.data)});),
      }.each { |code| js(store, code).should_not contain("postmessage_weak_origin"), code }
    end
  end

  it "reads a handler that jQuery, attachEvent or the copied `eventer` snippet registers" do
    with_store do |store|
      {
        %q($(window).on("message",function(e){run(e.originalEvent.data)});),
        %q(jQuery(window).bind("message.embed",e=>{run(e.originalEvent.data)});),
        %q(window.attachEvent("onmessage",function(e){run(e.data)});),
        %q(var eventer=window[eventMethod];eventer(messageEvent,function(e){run(e.data)},false);),
      }.each { |code| js(store, code).should contain("postmessage_no_origin"), code }
      {
        %q($(window).on("message",function(e){if(e.originalEvent.origin!==T)return;run(e.originalEvent.data)});),
        %q($(socket).on("message",function(e){run(e.originalEvent.data)});),
        %q($(window).on("messages",function(e){run(e)});),
        %q(eventer(messageEvent,function(e){if(e.origin!==T)return;run(e.data)},false);),
      }.each { |code| js(store, code).should_not contain("postmessage_no_origin"), code }
    end
  end

  it "judges the function a handler gives the event to, only where it is that one" do
    with_store do |store|
      listen = %q(window.addEventListener("message",e=>%s);)
      {
        listen % "this.dispatch(e,e.data)" + "class A{dispatch(e,t){run(t)}}",
        listen % "{read(e)}" + "function read(e){const{data:t}=e;run(t)}",
        listen % "{read(e)}" + "function read(e,t){run(JSON.parse(e.data),t)}",
        %q(window.addEventListener("message",read);function read(e){let {data}=e;run(data)}),
        # A function of the inner scope, under the name of the module's own parameter.
        %q(m={1:(e,t,n)=>{t.Z=function(){window.addEventListener("message",e);function e(e){run(e.data)}}}}),
        "m={1:(e,t,n)=>{#{"t.a=1;" * 400}t.Z=()=>{let e=e=>{run(e.data)};window.addEventListener(\"message\",e)}}}",
        # The message read some other way: a snippet for old browsers, jQuery's event, one taken apart.
        listen % "{read(e)}" + %q(function read(e){var k=e.message?"message":"data";run(e[k])}),
        listen % "{read(e)}" + "function read(e){var t=e.originalEvent||e;run(t.data)}",
        listen % "{read(e)}" + "function read({data:t}){run(t)}",
        listen % "{this.on(e)}" + "class A{on({data:t}){run(t)}}",
        # The parser answers with the message and checks nobody.
        listen % "{read(e)}" + "function read(e){var t=parse(e);run(t,e.data.x)}",
        # Told of the event, nobody judges it, and the `e` of a `catch` or a callback is another.
        listen % "this.on(e)" + %q(class A{on(e){run(e.data),this.emit("message",e)}}),
        listen % "this.on(e)" + "class A{on(e){try{run(JSON.parse(e.data))}catch(e){const r=this.fail(e)}}}",
        "this.on=this.on.bind(this);" + listen % "this.on(e)" + "class A{on(e){e.data.map(function(e){return!f(e)})}}",
      }.each { |code| js(store, code).should contain("postmessage_no_origin"), code }
      {
        # What the caller of `use` gave, and not the function of that name.
        "function n(e){return e.data}function use(n){#{listen % "n(e)"}}",
        # Another object's method, or one of two.
        listen % "this.props.onMessage(e)" + "x({onMessage:function(e){log(e.data)}})",
        listen % "this.onMessage(e)" + "class A{onMessage({origin:o,data:t}){o===H&&run(t)}}class B{onMessage(e){run(e.data)}}",
        listen % "bus.handle(e)" + "class A{handle(e){run(e.data)}}",
        listen % "this.handle(e)" + "class A{handle=e=>this.run(e)}class B{handle(e){run(e.data)}}",
        "this.handle=o.handle;" + listen % "this.handle(e)" + "class B{handle(e){run(e.data)}}",
        listen % "console.log(e)" + "class A{log(e){run(e.data)}}",
        listen % "{read(e)}" + "function read({origin:o,data:t}){o===H&&run(t)}",
        # It gives the event to one more, which may check it.
        listen % "this.onMessage(e)" + "class A{onMessage(e){const t=this.unwrap(e);t&&run(t)}}",
        listen % "this.onMessage(e)" + "class A{onMessage(e){if(!e.isTrusted||!this.ours(e))return;run(e.data)}}",
      }.each { |code| js(store, code).should_not contain("postmessage_no_origin"), code }
    end
  end

  it "knows a check that a bundler calls out of another module" do
    with_store do |store|
      js(store, %q(window.addEventListener("message",e=>{if((0,A.db)(e))switch(e.data.type){case"a":run(e.data)}});)).should_not contain("postmessage_no_origin")
      js(store, %q(window.addEventListener("message",e=>{if(!(0,A.db)(e))return;run(e.data)});)).should_not contain("postmessage_no_origin")
      js(store, %q(window.addEventListener("message",e=>{if((0,A.isString)(e))return;run(e.data)});)).should contain("postmessage_no_origin")
      js(store, %q(window.addEventListener("message",e=>{if((0,A.db)(q))run(e.data)});)).should contain("postmessage_no_origin")
      js(store, %q(window.addEventListener("message",e=>{(0,A.isObject)(e)&&run(e.data)});)).should contain("postmessage_no_origin")
      js(store, %q(window.addEventListener("message",e=>{isObject(e)&&run(e.data)});)).should contain("postmessage_no_origin")
      js(store, %q(window.addEventListener("message",e=>{(0,A.ours)(e)&&run(e.data)});)).should_not contain("postmessage_no_origin")
      js(store, %q(window.addEventListener("message",e=>{return(0,A.ours)(e)&&run(e.data)});)).should_not contain("postmessage_no_origin")
    end
  end

  it "judges a handler by the function that reads the message for it" do
    with_store do |store|
      handler = %q(window.addEventListener("message",function(e){var r=X(e,n);t._set(r)});)
      js(store, handler + %q(function X(t,e){var n=t.data["k"];return"*"!==e&&t.origin!==e||!n?{}:n})).should_not contain("postmessage_no_origin")
      js(store, handler + %q(function X(t,e){return t.data["k"]})).should contain("postmessage_no_origin")
      js(store, handler).should_not contain("postmessage_no_origin") # it is made elsewhere
      js(store, %q(window.addEventListener("message",function(e){var r=X(e,n);t._set(e.data)});)).should contain("postmessage_no_origin")
      # The handler checks the sender itself, or reads the message from what the function made of it.
      parse = %q(function parse(e){return JSON.parse(e.data)}window.addEventListener("message",function(e){var m=parse(e);%s;run(m)});)
      {"if(e.origin!==\"https://a.test\")return", "if(e.source!==frame.contentWindow)return", "if(!trusted(e))return"}.each do |check|
        js(store, parse % check).should_not contain("postmessage_no_origin"), check
      end
      js(store, parse % "log(m)").should contain("postmessage_no_origin")
      ["", "function norm(e){return e||window.event}"].each do |norm|
        read = norm + %q(window.addEventListener("message",function(e){var o=norm(e);%srun(o.data)});)
        js(store, read % "").should contain("postmessage_no_origin")
        js(store, read % %q(if(o.origin!=="https://a.test")return;)).should_not contain("postmessage_no_origin")
        js(store, read % "var{data:d}=o;").should contain("postmessage_no_origin")
      end
      # The function checks, whatever the handler does with its answer and with an `e` of its own.
      checked = %q(function parse(e){if(e.origin===ours)return JSON.parse(e.data)}window.addEventListener("message",function(e){var t=parse(e);%s});)
      {"t&&resize(t.data)", "t&&t.items.forEach(function(e){add(e)})"}.each do |rest|
        js(store, checked % rest).should_not contain("postmessage_no_origin"), rest
      end
    end
  end

  it "is through a script of one name's functions, and one of nothing but brackets, at once" do
    with_store do |store|
      listener = %q(window.addEventListener("message",function(e){return n(e)});)
      [listener * 64 + "function n(e){run(e.data)}" * 2_000 + listener * 64,
       listener + ")/" * 120_000].each do |body|
        Time.measure { js(store, body) }.should be < 500.milliseconds
      end
    end
  end

  it "takes a parameter for its own function's alone" do
    with_store do |store|
      code = %q(function C(e){hook(()=>{let e=e=>{"x"===e.data.type&&run(1)};return window.addEventListener("message",e),()=>{}})})
      js(store, code).should contain("postmessage_no_origin")
    end
  end

  it "excuses the handler of a consent stub and not the one beside it" do
    with_store do |store|
      stub = %q(!function(){window.__tcfapi=function(c,v,cb){f.postMessage({__tcfapiCall:{command:c,callId:1}},"*")}}();)
      js(store, %q(window.addEventListener("message",function(e){box.innerHTML=e.data.html});) + stub).should contain("postmessage_no_origin")
      js(store, %q(window.addEventListener("message",function(e){var r=e.data[n];r&&api(r.command,function(v){e.source.postMessage({callId:r.callId},"*")})});) + stub)
        .should_not contain("postmessage_no_origin")
    end
  end

  it "rates a handler that takes a fixed signal alone Low" do
    with_store do |store|
      rate = ->(code : String) {
        probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/javascript\r\n\r\n", content_type: "application/javascript",
          target: "/app.js", body: code).select(&.code.==("postmessage_no_origin")).map(&.severity.label)
      }
      listen = %q(window.addEventListener("message",%s);)
      {
        %q(function(e){if(e.data==="close")modal.hide()}), %q(e=>{"ready"==e.data.type&&start()}),
        %q(function(e){switch(e.data){case"close":hide();break;case"open":show()}}),
        %q(e=>{e.data&&"object"==typeof e.data&&"READY"===e.data.type&&go()}),
      }.each { |handler| {handler, rate.call(listen % handler)}.should eq({handler, ["low"]}) }
      {
        %q(function(e){if(e.data.type==="go")location.href=e.data.url}), %q(e=>{e.data.type==="set"&&store.apply(e)}),
        %q(e=>{e.data[k]===1&&run()}),
      }.each { |handler| {handler, rate.call(listen % handler)}.should eq({handler, ["medium"]}) }
      # One finding for a script that has both, the stronger.
      rate.call(listen % %q(e=>{e.data==="a"&&b()}) + listen % %q(e=>{run(e.data)})).should eq(["medium"])
    end
  end

  it "knows a check whose function is elsewhere by where the call sits" do
    with_store do |store|
      listen = %q(window.addEventListener("message",e=>{%s});)
      {
        "if(!e.data||!J(hosts,e))return;run(e.data)", "ours(e)&&run(e.data)", "const ok=ours(e);if(!ok)return;run(e.data)",
        "ours(e)?run(e.data):drop()", "if(A&&ours(cfg,e)){run(e.data)}", "if(ours(e)===!1)return;run(e.data)",
        "if(!this.allowed(e,this.hosts()))return;run(e.data)", "if(!ours({hosts:{a:1}},e))return;run(e.data)", %q(if(!ours(e,"a;b{"))return;run(e.data)),
        "if(!ours(e,[#{(1..40).join(',') { |i| %("https://a#{i}.acme.test") }}]))return;run(e.data)",
        "const f=frameOf(e);if(!f)return;f.show(e.data)", "e.data&&a(e)&&run(e.data)", "if(getOrigin(e)!==HOST)return;run(e.data)",
        "if((0,o.senderOf)(e)!==frame.contentWindow)return;run(e.data)", "if(trusts(e)===undefined)return;run(e.data)",
        "if(domainOf(e)!==location.hostname)return;run(e.data)", "o.isTrusted?.(e)&&run(e.data)",
        %q(typeof o.isTrusted==="function"&&o.isTrusted(e)&&run(e.data)),
      }.each { |body| {body, js(store, listen % body).includes?("postmessage_no_origin")}.should eq({body, false}) }
      {
        "log(e)||run(e.data)".sub("log", "console.log"), "track(e);run(e.data)", "const m=parse(e);if(ready)run(m,e.data)", "if(isObject(e))run(e.data)",
        %q(if("resize"===_.get(e,"data.type"))run(e.data)), %q(e&&hasOwn.call(e,"data")&&run(e.data)), "if(!isJson(e))return;run(e.data)", "bus.emit(e)&&run(e.data)", "if(e.data&&typeOf(e)===NAV)run(e.data)",
        "const h=on[e.data.type];if(h&&h(e))return;run(e.data)", "if(!e.data)return;const m=parse(e);if(!m)return;go(m.url)",
        "if(!e.data)return;const u=url(e);if(u)location.href=u", "if(!e.data)return;const m=parse(e);if(!m)return;const{type:n}=m;on[n]()",
        "if(o.cb&&!1===o.cb(e))return;run(e.data)", "if(!o.cb||o.cb(e))run(e.data)", "if(o.cb?.(e))return;run(e.data)",
        %q(if("function"==typeof o.cb&&!1===o.cb.call(this,e))return;run(e.data)),
        %q(if(e.data&&this.iframe.getType(e)==="nav")run(e.data)), %q(if(e.data&&"nav"===this.source.typeOf(e))run(e.data)),
      }.each { |body| {body, js(store, listen % body).includes?("postmessage_no_origin")}.should eq({body, true}) }
    end
  end

  it "passes over a service worker, an empty handler and a message of the script's own" do
    with_store do |store|
      {
        %q(self.addEventListener("message",e=>{e.waitUntil(warm(e.data.urls))});), %q(window.addEventListener("message",function(){});),
        %q(var n="run-"+Math.random();window.addEventListener("message",e=>{e.data===n&&t(e)});),
      }.each { |code| {code, js(store, code)}.should eq({code, ["missing_hsts"]}) }
      {
        %q(var n="run";window.addEventListener("message",e=>{e.data===n&&t(e)});),
        # Another message as well, and a name of another function.
        %q(var n="run-"+Math.random();window.addEventListener("message",e=>{e.data===n?t():run(e.data)});),
        %q(function a(){var n="id"+Math.random();return n}function b(n,t){window.addEventListener("message",e=>{e.data===n&&t(e)})}),
        %q(window.addEventListener("message",e=>{queue.waitUntil(run(e.data))});),
        %q(var n="run-"+Math.random();window.addEventListener("message",e=>{if(e.data===n)return t();run(e)});),
        %q(var n="run-"+Math.random();window.addEventListener("message",e=>{e.data===n?t():run(e)});),
        %q(var n="run-"+Math.random();window.addEventListener("message",e=>{if(e.data!==n)return run(e);t()});),
        %q(var n="run-"+Math.random();window.addEventListener("message",e=>{e.data!==n||t(),run(e)});),
        # The helper has a condition of its own, and the message is read here.
        %q(function kind(t){return isOld(t)?JSON.parse(t.data).type:t.data.type}window.addEventListener("message",e=>{const k=kind(e);if("nav"===k)go(e.data.url)});),
      }.each { |code| {code, js(store, code).includes?("postmessage_no_origin")}.should eq({code, true}) }
    end
  end

  it "takes the window asked for next to a weak origin check for the check" do
    with_store do |store|
      listen = %q(window.addEventListener("message",e=>{if(%s)run(e.data)});)
      js(store, listen % "e.origin.startsWith('https://a.com')&&e.source===frame.contentWindow").should_not contain("postmessage_weak_origin")
      js(store, listen % "e.origin.startsWith('https://a.com')||e.source===frame.contentWindow").should contain("postmessage_weak_origin")
      js(store, listen % "e.origin.startsWith('https://a.com')").should contain("postmessage_weak_origin")
      ["window.parent", "globalThis.parent", "(window.opener||window.parent)", "w"].each do |window|
        {window, js(store, listen % "e.origin.startsWith('https://a.com')&&e.source===#{window}").includes?("postmessage_weak_origin")}.should eq({window, true})
      end
    end
  end

  it "passes over a post of what the script spells out or of the page's size" do
    with_store do |store|
      post = ->(what : String) { js(store, "parent.postMessage(#{what},\"*\");").includes?("postmessage_wildcard") }
      [%q({type:"a",data:{event:"register"}}), %q(open?"opened":"closed"), %q({h:document.body.scrollHeight}), %q({a:[1,"b"]})]
        .each { |what| {what, post.call(what)}.should eq({what, false}) }
      [%q({type:"a",data:{token:t}}), %q(open?user:"closed"), %q({h:user.name}), %q({a:[1,b]}), %q(user.loggedIn?"in":"out"),
       %q(signedIn?"in":"out"), %q(hasAccount?1:0), %q(n?"in":"out")]
        .each { |what| {what, post.call(what)}.should eq({what, true}) }
    end
  end

  it "takes the domain of the page and not of a frame it made" do
    with_store do |store|
      js(store, "B.frame.document.domain=B.window.document.domain;").should_not contain("document_domain_set")
      [%q(document.domain="acme.test";), "window.document.domain=d;", "f.document.domain=d;", "window.document.domain=top.document.domain;"]
        .each { |code| {code, js(store, code).includes?("document_domain_set")}.should eq({code, true}) }
    end
  end

  it "rates a signal by what the handler does for it" do
    with_store do |store|
      severity = ->(handler : String) do
        probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/javascript\r\n\r\n", content_type: "application/javascript",
          body: "window.addEventListener(\"message\",#{handler});").find(&.code.==("postmessage_no_origin")).try(&.severity)
      end
      low, medium = Gori::Store::Severity::Low, Gori::Store::Severity::Medium
      [%q(e=>{e.data==="close"&&modal.hide()}), %q(function(){reload()}), %q(e=>{if(e.data==="ping")parent.postMessage("pong","*")})]
        .each { |handler| {handler, severity.call(handler)}.should eq({handler, low}) }
      [%q(e=>{if(e.data==="token")parent.postMessage({token:t},"*")}), %q(e=>{e.data==="logout"&&fetch("/logout",{method:"POST"})}),
       %q(function({data:t}){api[t.name]()}), %q(function(...t){run(t[0].data)}), %q(e=>{e.data==="logout"&&axios.post("/logout")}),
       %q(function(e){e.data&&cb.apply(this,arguments)})]
        .each { |handler| {handler, severity.call(handler)}.should eq({handler, medium}) }
    end
  end

  it "takes a call id for a consent framework's only where one is named" do
    with_store do |store|
      bridge = %q(window.addEventListener("message",e=>{const{callId:t,method:n,args:r}=e.data;api[n](...r)});)
      far = "function z(){#{"q(1);" * 400}}"
      js(store, "#{bridge}#{far}window.__tcfapi&&go();").should contain("postmessage_no_origin")
      js(store, "#{bridge}window.__tcfapi&&go();").should_not contain("postmessage_no_origin")
      js(store, %q(parent.postMessage({callId:n,token:t},"*");) + "#{far}window.__gpp&&go();").should contain("postmessage_wildcard")
      js(store, %q(parent.postMessage({W:{command:"ping",callId:n}},"*");) + "#{far}window.__gpp&&go();").should_not contain("postmessage_wildcard")
      # Another bridge has a command and an id as well.
      js(store, %q(frame.postMessage({command:"login",callId:n,token:t},"*");) + "#{far}window.__gpp&&go();").should contain("postmessage_wildcard")
      js(store, %q(window.addEventListener("message",e=>{const{callId:t,command:n,args:r}=e.data;api[n](...r)});) + "#{far}window.__gpp&&go();").should contain("postmessage_no_origin")
    end
  end

  it "follows the event to the parameter it is given for" do
    with_store do |store|
      listen = %q(window.addEventListener("message",e=>{handle({debug:!1},e)});)
      js(store, "function handle(o,t){run(t.data)}#{listen}").should contain("postmessage_no_origin")
      js(store, "function handle(o,t){if(t.origin!==HOST)return;run(t.data)}#{listen}").should_not contain("postmessage_no_origin")
      # Given the message as well, it is the sender's whatever becomes of the event.
      both = %q(window.addEventListener("message",e=>handle(e.data,e));)
      js(store, "function handle(d,t){go(d,t)}#{both}").should contain("postmessage_no_origin")
      js(store, "function handle(d,t){location.href=d.url}#{both}").should contain("postmessage_no_origin")
      js(store, "function handle(d,t){if(t.origin!==HOST)return;go(d,t)}#{both}").should_not contain("postmessage_no_origin")
    end
  end

  it "reports a secret that a server wrote into the answer to a signal" do
    with_store do |store|
      page = ->(what : String) do
        probe_analyze_html(store, %(<script>window.addEventListener("message",e=>{if(e.data==="ask")opener.postMessage(#{what},"*")});</script>))
          .find(&.code.==("postmessage_no_origin")).try(&.severity)
      end
      page.call(%({token:"k3j9x7q2m5v8b1n4c6z0"})).should eq(Gori::Store::Severity::Medium)
      page.call(%("pong")).should eq(Gori::Store::Severity::Low)
    end
  end

  it "knows a signal and a size however the message is taken apart" do
    with_store do |store|
      severity = ->(code : String) do
        probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/javascript\r\n\r\n", content_type: "application/javascript",
          body: code).select(&.code.==("postmessage_no_origin")).map(&.severity.label)
      end
      listen = %q(window.addEventListener("message",%s);)
      {
        # Under a name, out of the event or its data, and through JSON.
        %q(function(e){var t=e.data;"close"===t.type&&n()}), %q(({data:e})=>{"close"===e&&n()}),
        %q(e=>{let{type:t}=e.data;switch(t){case"open":o();break;case"close":c()}}),
        %q(function(t){try{var o=t&&""!=t.data&&JSON.parse(t.data);if(o&&"saved"==o.message){r(a())}}catch(t){}}),
        # What compilers make of `?.`, a constant of another module, and a look at the event first.
        %q(function(e){"success"===(null==e?void 0:e.data)?t(!0):"failure"===(null==e?void 0:e.data)&&t(!1)}),
        %q(e=>{var t;(null==(t=e.data)?void 0:t.key)==="Escape"&&l()}), %q(e=>{e.data?.message===c.NX&&t(!0)}),
        %q(e=>{e&&e.data&&"ready"==e.data&&hide()}), %q(e=>{e.preventDefault(),"theme"===e.data&&a(c())}),
        # The height of a frame, which a page can be made ugly with.
        %q(e=>{e.data.type==="resize"&&(document.getElementById("w").style.height=e.data.height+"px")}),
        %q(e=>{e.data?.type==="size"&&(C.current.style.height=`${e.data.height}px`)}),
      }.each { |handler| {handler, severity.call(listen % handler)}.should eq({handler, ["low"]}) }
      {
        %q(function(e){var t=e.data;"go"===t.type&&n(t.url)}), %q(({data:e})=>{"set"===e.type&&n(e)}),
        %q(e=>{let{type:t,html:h}=e.data;"set"===t&&(b.innerHTML=h)}),
        %q(e=>{e.data.type==="resize"&&(b.style.cssText=e.data.css)}),
      }.each { |handler| {handler, severity.call(listen % handler)}.should eq({handler, ["medium"]}) }
      # Nothing but the log.
      {
        %q(e=>{console.debug("Incoming: ",e)}), %q(e=>{console.log("message",e.data)}),
        %q(e=>{if(e.data.type!=="bag")return;console.log(`received: ${JSON.stringify(e.data)}`)}),
      }.each { |handler| {handler, severity.call(listen % handler)}.should eq({handler, [] of String}) }
    end
  end

  it "takes an origin for a check only where it is asked about" do
    with_store do |store|
      {
        %q(function(e){var o=e.origin||e.originalEvent.origin;localStorage.setItem("t",e.data.token)}),
        %q(function(e){var o=e.origin;localStorage.setItem("t",e.data.token);e.source.postMessage("ok",o)}),
        %q(({data:t,origin:n,source:r})=>{localStorage.setItem("t",t.token);r.postMessage("ok",n)}),
        %q(e=>{const{data:t,origin:n}=e;localStorage.setItem("t",t.token);console.log(n)}),
      }.each { |handler| js(store, %q(window.addEventListener("message",%s);) % handler).should contain("postmessage_no_origin"), handler }
      {
        %q(function(e){var o=e.origin;if(o!==HOST)return;localStorage.setItem("t",e.data.token)}),
        %q(({data:t,origin:n})=>{n===HOST&&localStorage.setItem("t",t.token)}),
        %q(e=>{const{data:t,origin:n}=e;if(!HOSTS.includes(n))return;localStorage.setItem("t",t.token)}),
        %q(function(e){var o=e.origin;allowed(o)&&localStorage.setItem("t",e.data.token)}),
        # The sender is looked up, and only one that was found is given the message.
        %q(e=>{const t=frameOf(e);if(t===null)return;t.show(e.data)}), %q(e=>{const t=frameOf(e);t?.show(e.data)}),
      }.each { |handler| js(store, %q(window.addEventListener("message",%s);) % handler).should_not contain("postmessage_no_origin"), handler }
    end
  end

  it "passes over the answer to a question of the script's own" do
    with_store do |store|
      {
        %q(const f=""+(1e9*Math.random()|0);window.addEventListener("message",function l(k){var m=JSON.parse(k.data);m.requestID===f&&t(m.reply.uuid)});),
        %q(let n=crypto.randomUUID(),i=e=>{let{data:r}=e;r.$id===n&&t(r.$data)};window.addEventListener("message",i);),
        %q(this.id=Math.random().toString(36).slice(2,8);window.addEventListener("message",({data:e})=>{e?.action==="OK"&&e.id===this.id&&run(e.payload)});),
      }.each { |code| js(store, code).should_not contain("postmessage_no_origin"), code }
      {
        # An id that is no secret, and one that guards something else.
        %q(const f="w1";window.addEventListener("message",function l(k){var m=JSON.parse(k.data);m.requestID===f&&t(m.reply.uuid)});),
        %q(let n=crypto.randomUUID();window.addEventListener("message",e=>{e.data.id===n&&a();run(e.data)});),
      }.each { |code| js(store, code).should contain("postmessage_no_origin"), code }
    end
  end

  it "finds the method of a compiled class" do
    with_store do |store|
      {
        %q((0,i.default)(this,"onMessage",e=>{localStorage.setItem("t",e.data.token)}),window.addEventListener("message",this.onMessage);),
        %q(return(0,a.A)(t,[{key:"on",value:function(){window.addEventListener("message",this.onMessage)}},{key:"onMessage",value:function(e){localStorage.setItem("t",e.data.token)}}])),
        %q((0,c.Z)(F,[{key:"init",value:function(){window.addEventListener("message",this.go.bind(this))}},{key:"go",value:function(e){localStorage.setItem("t",e.data.token)}}]);),
        %q(n.go=function(e){localStorage.setItem("t",e.data.token)};n.init=function(){window.addEventListener("message",n.go)};),
      }.each do |code|
        js(store, code).should contain("postmessage_no_origin"), code
        checked = code.sub("{localStorage", "{if(e.origin!==HOST)return;localStorage")
        js(store, checked).should_not contain("postmessage_no_origin"), checked
      end
    end
  end

  it "passes over a post of the page's size, whatever carries it" do
    with_store do |store|
      {
        %q(window.parent.postMessage(`resize:${document.body.scrollHeight}`,"*");),
        %q(window.parent.postMessage({type:"resize",height:e[0].contentRect.height},"*");),
        %q(window.parent.postMessage({type:"resize",payload:{height:h,width:w}},"*");), %q(window.parent.postMessage({type:c.READY},"*");),
      }.each { |code| js(store, code).should_not contain("postmessage_wildcard"), code }
      [%q(window.parent.postMessage(`token:${session.token}`,"*");), %q(window.parent.postMessage({type:c.READY,user:u},"*");)]
        .each { |code| js(store, code).should contain("postmessage_wildcard"), code }
    end
  end

  it "reports a message that a handler keeps for the rest of the script" do
    with_store do |store|
      seen = ->(code : String) { messages(store, code) }
      listen = ->(handler : String) { "window.addEventListener(\"message\",#{handler});" }
      taken = "message listener, no .origin or .source check"
      signal = "message listener that takes a fixed signal, no .origin or .source check"
      found = ->(code : String) { probe_check(Gori::Probe::Passive::PostMessage.new, probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", content_type: "application/javascript", body: code)).map(&.evidence) }
      [
        %q(e=>{if(e.data&&e.data.type==="AUTH"){t=e.data.token,i=e.data.user}}), %q(function(e){options=e.data||{};init()}),
        %q(function(e){try{state=JSON.parse(e.data)}catch(e){}}), %q(e=>i=e.data.token),
        # A part of the pattern that cannot be followed.
        %q(({data})=>{if(typeof data==="string")data=JSON.parse(data);if(data.type==="go")router.push(data.path)}),
        %q(({data:{type:e,...t}})=>{"SET"===e&&store.set(t)}), %q(({data:[type,payload]})=>{if(type==="render")draw(payload)}),
        # One that goes on out of sight.
        %q(function(e){var t=e.data;if("a"===t.type){) + "f(\"aaaaaaaaaaaaaaaaaa\");" * 100 + %q(}run(t.html)}),
        # What a constant says is a secret.
        %q(e=>{"get-token"===e.data&&e.source.postMessage({token:config.AUTH_TOKEN},e.origin)}),
      ].each { |handler| {handler, found.call(listen.call(handler))}.should eq({handler, [taken]}) }
      found.call(listen.call(%q(function(e){var a=1,t=e.data;"close"===t&&m.hide()}))).should eq([signal])
      [
        # Checked, in a pattern that cannot be followed.
        %q(({origin:t,data:{type:n,payload:{id:r}}})=>{t===A&&"x"===n&&o(r)}), %q(({data:e,origin:t}={})=>{t===A&&n(e)}),
        %q(e=>{lastOrigin=e.origin;if(!okOrigin())return;go(e.data)}),
        # A fixed answer.
        %q(e=>{const{data:t,origin:n,source:r}=e;"ping"===t&&r.postMessage("pong",n)}),
        %q(({data,origin,source})=>{if(data!=="ping")return;source.postMessage("pong",origin)}),
      ].each { |handler| {handler, seen.call(listen.call(handler))}.should eq({handler, [] of String}) }
    end
  end

  it "takes a comparison with an id of the script's own for one only where it decides alone" do
    with_store do |store|
      own = ->(body : String) { messages(store, "const n=crypto.randomUUID();window.addEventListener(\"message\",e=>{#{body}});") }
      [%q(if(e.data.to==="*"||e.data.to===n)draw(e.data.html)), %q(if(e.data.type!=="cfg"&&e.data.id!==n)return;run(e.data.code)),
       %q(if(e.data==="close")modal.hide();if(e.data.id===n)t(e.data))].each { |body| {body, own.call(body)}.should eq({body, ["postmessage_no_origin"]}) }
      [%q(if(e.data.type!=="cfg"||e.data.id!==n)return;run(e.data.code)), %q(if(!e.data)return;if(e.data.id===n)t(e.data)), %q(e.data&&e.data.id===n&&t(e.data))]
        .each { |body| {body, own.call(body)}.should eq({body, [] of String}) }
    end
  end

  it "reads a method by its name where a bundle has that in quotes as well" do
    with_store do |store|
      own = "class B{c(){window.addEventListener(\"message\",this.onMessage)}onMessage(e){this.store.set(e.data)}}"
      ["", "n.d(t,\"onMessage\",(function(){return r}));", "bus.on(a,\"onMessage\",e=>{q(e)});"].each { |front| messages(store, front + own).should eq(["postmessage_no_origin"]), front }
      field = "constructor(){(0,o.default)(this,\"onMessage\",e=>{this.store.set(e.data)});window.addEventListener(\"message\",this.onMessage)}"
      messages(store, "n.d(t,\"onMessage\",(function(){return r}));class B{#{field}}").should eq(["postmessage_no_origin"])
    end
  end

  it "tells a constant's name that is a secret's from a message's kind" do
    with_store do |store|
      [%q({type:"auth",token:window.APP.CSRF_TOKEN}), %q(window.__ENV.ACCESS_TOKEN), %q({key:CONFIG.API_KEY}), %q({jwt:n.default.JWT})]
        .each { |payload| {payload, messages(store, "parent.postMessage(#{payload},\"*\");")}.should eq({payload, ["postmessage_wildcard"]}) }
      [%q({type:E.TOKEN_READY}), %q(c.READY), %q({type:c.READY,height:h})]
        .each { |payload| {payload, messages(store, "parent.postMessage(#{payload},\"*\");")}.should eq({payload, [] of String}) }
    end
  end

  it "takes nothing for granted of a handler that is longer than what is read" do
    with_store do |store|
      long = "m.step(\"abcdefghijklmnop\");" * 120
      ["if(e.data.type===E.A){#{long}}else if(e.data.type===E.B)store.set(e.data.v)", "if(!e||!e.data)return;#{long}store.set(e.data)", "console.log(e.data);#{long}store.set(e.data)"]
        .each { |body| rated(store, body).should eq([Gori::Store::Severity::Medium]), body[0, 60] }
      rated(store, "if(e.data.id===n)ok(e.data);#{long}store.set(e.data)", "const n=crypto.randomUUID();").should eq([Gori::Store::Severity::Medium])
    end
  end

  it "asks for an id of the script's own on every way to the message" do
    with_store do |store|
      own = ->(body : String) { rated(store, body, "const n=crypto.randomUUID();") }
      medium = [Gori::Store::Severity::Medium]
      ["if(\"a\"===e.data.type){if(e.data.id!==n)return;ok(e.data)}else token=e.data.token", "if(e.data.r){if(e.data.id!==n)return;ok(e.data)}if(e.data.html)add(e.data.html)",
       "if(\"a\"===e.data.type||\"b\"===e.data.type&&e.data.id===n)go(e.data)", "if(a&&e.data.id!==n)return;go(e.data)"].each { |body| own.call(body).should eq(medium), body }
      ["try{if(e.data.id!==n)return;ok(e.data)}catch(r){}", "if((a||b)&&e.data.id===n)go(e.data)", "const t=e.data;if(t&&t.id!==n)return;go(t)",
       "if(e.data&&e.data.id!==n)return;go(e.data)"].each { |body| own.call(body).should be_empty, body }
    end
  end

  it "sees what a handler does on its way to an answer, and in its log" do
    with_store do |store|
      medium = [Gori::Store::Severity::Medium]
      ["if(!save(e.data))return;e.source.postMessage(\"ok\",e.origin)", "if((token=e.data.token)===\"\")return;e.source.postMessage(\"ok\",e.origin)", "console.log(\"r\",handle(e.data))"]
        .each { |body| rated(store, body).should eq(medium), body }
      ["if(e.data!==\"ping\")return;e.source.postMessage(\"pong\",e.origin)", "if(!KNOWN.includes(e.data.type))return;e.source.postMessage(\"pong\",e.origin)",
       "if(!e.data||(e.data.type!==\"ping\"))return;e.source.postMessage(\"pong\",e.origin)", "console.log(\"got\",JSON.stringify(e.data))"].each { |body| rated(store, body).should be_empty, body }
    end
  end

  it "takes a constant for a secret by its name, and no global of the page for one" do
    with_store do |store|
      sent = ->(value : String) { messages(store, "parent.postMessage({type:\"init\",v:#{value}},\"*\");") }
      ["window.APP.XSRF", "window.APP.BUILD", "c.OTP", "c.LOGIN_PIN", "c.PHPSESSID_SID", "c.CUSTOMER_ID", "c.NONCE"].each { |value| sent.call(value).should eq(["postmessage_wildcard"]), value }
      ["c.READY", "c.SHIPPING", "c.SIDEBAR", "c.MICROPHONE"].each { |value| sent.call(value).should be_empty, value }
    end
  end

  it "reads the last part of a condition with commas in it" do
    with_store do |store|
      {"if(n=1,e.origin===A){s.src=e.data.u}" => false, "if(n=1,e.origin===A&&n){el.innerHTML=e.data}" => false,
       "if(e.origin===A,n){el.innerHTML=e.data}" => true, "if(n=1,e.origin===A||n){el.innerHTML=e.data}" => true, "if(n=1,n){el.innerHTML=e.data}" => true,
      }.each do |body, is|
        code = "var A=\"https://acme.test\",s=document.createElement(\"script\");window.addEventListener(\"message\",function(e){var n;#{body}});"
        {body, js(store, code).includes?("dom_xss")}.should eq({body, is})
      end
    end
  end

  it "reads a check that a name keeps, and what stands behind one in the condition" do
    with_store do |store|
      sink = "el.innerHTML=e.data.html"
      {"if(i=L.includes(e.origin),i){#{sink}}" => false, "if(i=L.includes(e.origin),!i)return;#{sink}" => false, "if(w.n++,i=L.some(function(t){return t===e.origin}),!!i){#{sink}}" => false,
       "if(e.origin===A&&(i=!0),i){#{sink}}" => false, "if(i=e.origin!==A,i)return;#{sink}" => false,
       "if(w.n++,e.origin===A&&(#{sink},e.data.close)){w.close();return}" => false, "if(w.n++,e.origin!==A||(#{sink},!e.data.l))for(const t of e.data.l)w.z(t)" => false,
       # As a formatter breaks the lines, with an object in front, and with more behind the name.
       "if (\n e.origin !== A &&\n e.origin !== B\n) {\n return;\n}\n#{sink}" => false, "if (\n !L.includes(\n e.origin\n )\n) return;\n#{sink}" => false,
       "if(t={a:1},e.origin===A){#{sink}}" => false, "if(i=L.includes(e.origin),i&&e.data){#{sink}}" => false,
       "if(i=L.includes(e.origin),!i||!e.data)return;#{sink}" => false, "if(e.origin===A&&a||e.origin===B&&b){#{sink}}" => false,
       "if(e.origin===A&&a||b){#{sink}}" => true, "if(i=L.includes(e.origin),i||e.data){#{sink}}" => true,
       "if(i=L.includes(e.origin),!i&&!e.data)return;#{sink}" => true,
       "if(i=L.includes(e.origin),i)return;#{sink}" => true, "if(j=L.includes(e.origin),i){#{sink}}" => true, "if(i=e.origin!==A,i){#{sink}}" => true,
       "if(e.origin!==A||(i=!0),!i){#{sink}}" => true, "if(#{sink},e.origin===A){w.z()}" => true, "if(e.origin===A||(#{sink},1))w.z()" => true,
       "if(e.origin!==A){#{sink};return}w.z()" => true,
       # The name lets a sender in for another reason too.
       "if(cfg.dev&&(i=!0),e.origin===A&&(i=!0),i){#{sink}}" => true, "if(e.origin===A&&(i=!0),cfg.dev&&(i=!0),i){#{sink}}" => true,
       "i=cfg.any;if(e.origin===A&&(i=!0),i){#{sink}}" => true, "if(i=L.includes(e.origin),i||(i=cfg.any),!i)return;#{sink}" => true,
       "if(i=L.includes(e.origin),i||=cfg.any,!i)return;#{sink}" => true, "if(i=L.includes(e.origin),i){#{sink};i=e.data.type}" => false}.each do |body, is|
        code = "var A=\"https://acme.test\",L=[A];window.addEventListener(\"message\",function(e){var i=!1;#{body}});"
        {body, js(store, code).includes?("dom_xss")}.should eq({body, is})
      end
    end
  end
end
