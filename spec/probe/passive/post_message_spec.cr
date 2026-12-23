require "../../spec_helper"
require "../../support/probe_harness"

private def js(store, code : String, target = "/app.js") : Array(String)
  probe_codes_of(probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/javascript\r\n\r\n",
    content_type: "application/javascript", body: code, target: target))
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
        %q(window.addEventListener("message",function(e){run(e)});),
        %q(window.addEventListener("message",e=>{let{type:t}=e.data;go(e,t)});),
        # Terser wraps a callback in parentheses.
        %q(window.addEventListener("message",(e=>{run(e.data)}));),
        %q(window.addEventListener("message",(function(e){run(e.data)}),!1);),
        %q(window.onmessage=((e)=>{run(e.data)});),
        # Not a verdict on the event.
        %q(window.addEventListener("message",function(e){if(isObject(e.data))run(e.data)});),
        %q(window.addEventListener("message",function(e){if(isString(e))return;run(e.data)});),
        %q(window.addEventListener("message",function(e){if(!e||Array.isArray(e))return;run(e.data)});),
      }.each { |code| js(store, code).should contain("postmessage_no_origin"), code }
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
        "window.parent.postMessage(\n  { type: \"token\", note: \"a) b\" },\n  \"*\",\n);",
        %q(w.postMessage(m,{targetOrigin:"*"});),
        %q(w.postMessage(JSON.stringify({a:1}),"*");),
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
end
