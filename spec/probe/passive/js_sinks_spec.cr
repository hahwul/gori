require "../../spec_helper"
require "../../support/probe_harness"

private def sinks(store, code : String) : Array(String?)
  probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", content_type: "text/javascript", target: "/app.js", body: code)
    .select(&.code.==("dom_xss")).map(&.evidence)
end

private def on_page(store, code : String, target : String) : Array(String?)
  probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", content_type: "text/html", target: target, body: "<html><body><script>#{code}</script></body></html>")
    .select(&.code.==("dom_xss")).map(&.evidence)
end

private Q     = %(var q=new URLSearchParams(location.search).get("q");)
private READY = "$(document).ready(function(){"

describe Gori::Probe::Passive::JsScan do
  it "tells what an attribute is for by its name" do
    with_store do |store|
      {
        %(f.setAttribute("srcdoc",q);)                   => "location.search → iframe.srcdoc",
        %(b.setAttribute("onclick",q);)                  => "location.search → event handler attribute",
        %(b.setAttributeNS(null,"onclick",q);)           => "location.search → event handler attribute",
        %(a.setAttribute("href",q);)                     => "location.search → link or form address",
        %($("a.back").attr("href",q);)                   => "location.search → link or form address",
        %(b.setAttribute("data-q",q);)                   => nil,
        %(b.setAttribute("title",q);)                    => nil,
        %($("#q").attr("value",q);)                      => nil,
        %(img.setAttribute("src",q);)                    => nil,
        %(a.setAttribute("href","/find?q="+q);)          => nil,
        %(a.setAttribute("href",encodeURIComponent(q));) => nil,
      }.each { |code, evidence| {code, sinks(store, Q + code)}.should eq({code, [evidence].compact}) }
    end
  end

  it "reports the address of a link or a form only where the page's value begins it" do
    with_store do |store|
      {
        %(a.href=q;)                                                                         => true,
        %(a.href=q||"/";)                                                                    => true,
        %(b.formAction=location.hash.slice(1);)                                              => true,
        %(document.forms[0].action=q;)                                                       => true,
        %(h("a",{href:q},"x");)                                                              => true,
        %(h("a",{href:"/x/"+q},"x");)                                                        => false,
        %(a.href="https://x.acme.test/?q="+q;)                                               => false,
        %(a.href=location.href;)                                                             => false,
        %(a.href="/login"+location.search;)                                                  => false,
        %(var l=document.createElement("a");l.href=q;return l.hostname===location.hostname;) => false,
        %(if(/^\\/[^\\/]/.test(q)){a.href=q};)                                               => false,
        # It leads nowhere else as long as its first sign stays, or without a `:`.
        %(a.href=location.search.replace(/page=\\d+/,"page=2");)   => false,
        %(a.href=location.hash.split("?")[0];)                     => false,
        %(a.href=location.href.match(/^[^#]+/)[0];)                => false,
        %(a.href=location.pathname.split("/")[1];)                 => false,
        %(a.href=q.replace(/[^\\w\\/-]/g,"");)                     => false,
        %(var u=location.origin+"/"+q;a.href=u;)                   => false,
        %(var u=ok?location.origin+"/"+q:"/";a.href=u;)            => false,
        %(a.href=location.href.match(/^([^?]*)/)[1]+"?lang=en";)   => false,
        %(a.href=location.href.substring(location.origin.length);) => false,
        %(a.href=location.href.split(location.host)[1];)           => false,
        # A helper puts it into a path of the app, or gives the page's own address back.
        %(h("a",{href:paths.product(q)},"x");)                  => false,
        %(p.href=href||sanitizeAdParamsFromUrl(location.href);) => false,
        # No link and no form.
        %(this.action=q;)                  => false,
        %(data.action=q;)                  => false,
        %(gtag("event","click",{href:q});) => false,
      }.each { |code, is| {code, sinks(store, Q + code).includes?("location.search → link or form address") || sinks(store, Q + code).includes?("location.hash → link or form address")}.should eq({code, is}) }
      # A renderer calls what it walks through `e.data` as well.
      sinks(store, %(onmessage=function(e){return h("a",{href:e.data.uri})};)).should be_empty
    end
  end

  it "knows the source of a script and of a frame from that of a picture" do
    with_store do |store|
      {
        %(var s=document.createElement("script");s.src=q;)                                => "location.search → script.src",
        %(var s=document.createElement("script");s.text=q;)                               => "location.search → script text",
        %(const f=document.createElement("iframe");f.src=q;)                              => "location.search → iframe.src",
        %(document.getElementById("preview-frame").src=q;)                                => "location.search → iframe.src",
        %(import(q).then(run);)                                                           => "location.search → import()",
        %(img.src=q;)                                                                     => nil,
        %(scriptName.textContent=q;)                                                      => nil,
        %(el.textContent=q;)                                                              => nil,
        %(import("./lang/"+q+".js");)                                                     => nil,
        %(var s=document.createElement("script");s.src="/lang/"+q+".js";)                 => nil,
        %(var s=document.createElement("iframe");s.src="https://w.acme.test/embed?u="+q;) => nil,
        %(keyframe.src=q;)                                                                => nil,
        %(imgFrame.src=q;)                                                                => nil,
      }.each { |code, evidence| {code, sinks(store, Q + code)}.should eq({code, [evidence].compact}) }
    end
  end

  it "reads what jQuery is given in a variable" do
    with_store do |store|
      {
        %($("#list").append(q);)                       => "location.search → jQuery insertion of a variable",
        %($list.before(q);)                            => "location.search → jQuery insertion of a variable",
        %(document.execCommand("insertHTML",false,q);) => "location.search → execCommand(insertHTML)",
        %(document.execCommand("insertText",false,q);) => nil,
        # The DOM's own `append` takes a text for a text, and so does a form.
        %(list.append(q);)                             => nil,
        %(var d=new FormData();d.append("q",q);)       => nil,
        %($("#x").append(document.createTextNode(q));) => nil,
        %($("#x").append($("<b>").text(q));)           => nil,
        # Nor does an element that only holds it.
        %($("#x").append($("<option>").val(q));) => nil,
        %($("#x").append(new Option(q,q));)      => nil,
        %($("#x").get(0).append(q);)             => nil,
      }.each { |code, evidence| {code, sinks(store, Q + code)}.should eq({code, [evidence].compact}) }
    end
  end

  it "takes a hash without its # for markup that jQuery makes elements of" do
    with_store do |store|
      {
        %($(location.hash.slice(1)).show())                             => true,
        %(var h=decodeURIComponent(location.hash.slice(1));$(h).show()) => true,
        %($(location.hash.replace("#","")).show())                      => true,
        %($(location.hash.replace(/^#/,"")).show())                     => true,
        %($(location.hash).show())                                      => false,
        %($("#"+location.hash.slice(1)).show())                         => false,
        # The `#` stays.
        %($(location.hash.replace("r","n")).show())                              => false,
        %($(location.hash.replace("#!","#")).show())                             => false,
        %($(location.hash.replace("/","")).show())                               => false,
        %($(location.hash.replace("/","").slice(1)).show())                      => true,
        %($(location.hash.split("?")[0]).show())                                 => false,
        %($(location.hash.replace(/-tab$/,"")).show())                           => false,
        %($(decodeURIComponent(location.hash)).show())                           => false,
        %(var p=location.hash.split("/");$(p[0]).show())                         => false,
        %(var p=location.hash.split("/");$(p[1]).show())                         => true,
        %(var h=location.href.substring(location.href.indexOf("#"));$(h).show()) => false,
      }.each { |code, is| {code, sinks(store, READY + code + "});") == ["location.hash → jQuery()"]}.should eq({code, is}) }
      # `$` is what a minifier called something else.
      sinks(store, %(function $(a){return a+1}var h=location.hash.slice(1);$(h);)).should be_empty
    end
  end

  it "leaves out a value that nothing gets out of" do
    with_store do |store|
      {
        %(el.innerHTML='<a href="https://acme.test'+location.pathname+'">x</a>';)              => nil,
        %(el.innerHTML="<b>Path: </b>"+location.pathname;)                                     => nil,
        %(el.innerHTML=`<div data-src="${window.location.origin+window.location.pathname}">`;) => nil,
        %(el.innerHTML='<a href="/login?u='+encodeURIComponent(location.href)+'">x</a>';)      => nil,
        # A browser writes a quote in it as `%22`, unless it is taken apart first.
        %(el.innerHTML='<a href="'+location.href+'">x</a>';)                         => "location.href (URI-encoded) → innerHTML",
        %(el.innerHTML='<a href="'+decodeURIComponent(location.pathname)+'">x</a>';) => "location.href → innerHTML",
        # And writes no `'` so.
        %(el.innerHTML="<a href='"+location.pathname+"'>x</a>";)              => "location.href → innerHTML",
        %(el.innerHTML='<a onclick="go(\\''+location.pathname+'\\')">x</a>';) => "location.href → innerHTML",
        %(el.innerHTML=location.href;)                                        => "location.href → innerHTML",
        # Whatever takes it may decode it, and some attributes run what they have.
        %(el.innerHTML="<b>"+getParam(location.href,"q")+"</b>";)                                                                     => "location.href → innerHTML",
        %(el.innerHTML="<li>"+location.pathname.split("/").map(function(s){return decodeURIComponent(s)}).join("</li><li>")+"</li>";) => "location.href → innerHTML",
        %(el.innerHTML='<a href="javascript:view('+encodeURIComponent(location.hash)+')">x</a>';)                                     => "location.hash (URI-encoded) → innerHTML",
      }.each { |code, evidence| {code, sinks(store, code)}.should eq({code, [evidence].compact}) }
    end
  end

  it "does not carry a value into an address that the app begins" do
    with_store do |store|
      sinks(store, %(var n;return n="/list?tab="+(parse(location.href.split("?")[1]).tab||""),location.href=n)).should be_empty
      sinks(store, %(var n;return n=parse(location.href.split("?")[1]).next,location.href=n)).should eq(["location.href → location assignment"])
    end
  end

  it "keeps what a condition, a decoder or a cut makes of the address" do
    with_store do |store|
      {
        # `?q=/evil.test`
        %(#{Q}var u=q?"/"+q:"/";location.href=u;)                                     => "location.search → location assignment",
        %(#{Q}const u=q&&"/"+q;if(u)location.replace(u);)                             => "location.search → location.replace/assign",
        %(location.href=location.search.replace(/next=|\\?/g,"");)                    => "location.search → location assignment",
        %(location.href=location.search.replace(/lang=\\w+/,"lang=en");)              => nil,
        %(var u=decodeURIComponent(location.href);el.innerHTML="<b>"+u+"</b>";)       => "location.href → innerHTML",
        %(el.innerHTML='<iframe src="'+location.href.split("url=")[1]+'"></iframe>';) => "location.href → innerHTML",
        %(el.innerHTML='<iframe title="'+location.href.split("t=")[1]+'"></iframe>';) => "location.href (URI-encoded) → innerHTML",
        %(el.innerHTML='<a href="'+location.href.split("?")[0]+'?page=2">x</a>';)     => "location.href (URI-encoded) → innerHTML",
      }.each { |code, evidence| {code, sinks(store, code)}.should eq({code, [evidence].compact}) }
    end
  end

  it "follows a value of the request that the server wrote into a script" do
    with_store do |store|
      asked = "/find?q=zk7%20note%2F42xq"
      {
        %(var q="zk7 note/42xq";el.innerHTML=q;)             => "request parameter → innerHTML",
        %(el.innerHTML='zk7 note/42xq';)                     => "request parameter → innerHTML",
        %(var q="zk7 note\\/42xq";$("#x").html(q);)          => "request parameter → jQuery.html()",
        %(var q="zk7 note/42xq";el.textContent=q;)           => nil,
        %(var q="zk7 note/42xq";track(q);el.innerHTML="Hi";) => nil,
        # Only a part of a string: what the page says itself.
        %(el.innerHTML="All of zk7 note/42xq";)              => nil,
        %(el.innerHTML='<a title="zk7 note/42xq">x</a>';)    => nil,
        %(switch(s){case "zk7 note/42xq":el.innerHTML="a"};) => nil,
      }.each { |code, evidence| {code, on_page(store, code, asked)}.should eq({code, [evidence].compact}) }
      # What a page has in its scripts on its own.
      {"/a?tab=settings" => "settings", "/a?id=1234567890" => "1234567890", "/a?u=https%3A%2F%2Facme.test%2F" => "https://acme.test/", "/a?l=en-US" => "en-US",
       "/a?next=%2Fmain%2Findex.do" => "/main/index.do", "/a?d=2026%2F12%2F31" => "2026/12/31", "/a?tz=Asia%2FSeoul" => "Asia/Seoul", "/a?t=%23pjax-container" => "#pjax-container"}.each do |target, value|
        {target, on_page(store, %(el.innerHTML="#{value}";), target)}.should eq({target, [] of String?})
      end
    end
  end
end
