require "../../spec_helper"
require "../../support/probe_harness"

private def cspt_dets(store, js : String)
  probe_analyze_html(store, "<html><body><script>#{js}</script></body></html>").select(&.code.==("cspt_suspected"))
end

describe Gori::Probe::Passive::Cspt do
  it "flags a hash value in a fetch URL, Low, with labels only" do
    with_store do |store|
      dets = cspt_dets(store, %(fetch("/api/user/" + location.hash.slice(1));))
      dets.size.should eq(1)
      dets[0].severity.should eq(Gori::Store::Severity::Low)
      dets[0].evidence.should eq("location.hash → fetch")
      dets[0].category.should eq(Gori::Probe::Category::CLIENT)
    end
  end

  it "reports one detection per distinct source → sink on the host" do
    with_store do |store|
      cspt_dets(store, %(fetch("/a/" + location.hash.slice(1)); fetch("/b/" + location.hash.slice(1));)).size.should eq(1)
    end
  end

  it "stays quiet where a ../ cannot reach the path" do
    with_store do |store|
      # A whole hash is a fragment, which no request sends.
      cspt_dets(store, %(fetch("/api/" + window.location.hash);)).should be_empty
      # After the URL's `?` the value is query, not path.
      cspt_dets(store, %(fetch("/api/search?q=" + location.hash.slice(1));)).should be_empty
      cspt_dets(store, %(fetch(`/api/items?page=${location.hash.slice(1)}`);)).should be_empty
      # A multi-byte char in any literal of the script used to switch that cut off.
      cspt_dets(store, %(var m="café";fetch("/api/search?q=" + location.hash.slice(1));)).should be_empty
      cspt_dets(store, %(fetch(`/api/items?page=${location.hash.slice(1)}`); t("日本");)).should be_empty
      cspt_dets(store, %(var m="café";fetch("/api/" + location.hash.slice(1) + "?q=1");)).size.should eq(1)
      # The query of the other side of a `?:` says nothing of this one.
      cspt_dets(store, %(fetch(a?b+"&p=1":"/x/"+location.hash.slice(1));)).size.should eq(1)
      cspt_dets(store, %(fetch(a?"/y?p=1":"/x/"+location.hash.slice(1));)).size.should eq(1)
      cspt_dets(store, %(fetch(`/y?p=${a?b:c}&q=${location.hash.slice(1)}`);)).should be_empty
      cspt_dets(store, %(fetch(a?"/x":"/y?p="+(b?c:d)+location.hash.slice(1));)).should be_empty
      cspt_dets(store, %(fetch(a?"/y?p="+location.hash.slice(1):"/y");)).should be_empty
      cspt_dets(store, %(fetch("/y"+(a?"?p="+location.hash.slice(1):""));)).should be_empty
      # Nor does its `+`: the page asks for itself there.
      [%($.ajax({url:page?"?page="+page:location.href});), %($.get(u?u+"?ajax=1":location.href,f);), "fetch(p?`/l?p=${p}`:`${location.pathname}/data.json`);",
       %(fetch(p?location.pathname+"?p="+p:location.pathname);), %(fetch(p?"/l?p="+p:"".concat(location.pathname,"/x"));)]
        .each { |code| cspt_dets(store, code).should be_empty, code }
      [%(fetch("/api"+(p?"/l?p="+p:location.pathname));), %(fetch(p?"/l?p="+p:"/api"+location.pathname);), %(fetch(join("/api",p?"l?p="+p:location.pathname));)]
        .each { |code| cspt_dets(store, code).size.should eq(1), code }
      # An app-chosen prefix before the whole URL still counts.
      cspt_dets(store, %(fetch("/proxy/" + location.href);)).map(&.evidence).should eq(["location.href → fetch"])
    end
  end

  it "reads a value taken from the page's own address, at the front or inside the URL" do
    with_store do |store|
      # No `:` of a pattern ends it.
      cspt_dets(store, %(var id = /^#user:/.test(location.hash) ? location.hash.slice(6) : ""; fetch("/api/users/" + id);)).size.should eq(1)
      cspt_dets(store, %(id=/^#user:/.test(location.hash)?location.hash.slice(6):"",fetch("/api/users/"+id))).size.should eq(1)
      {
        %(fetch(location.href.split("path=")[1] + "/data");)           => "location.href → fetch",
        %(fetch("/api/" + location.pathname.split("/")[2] + "/x");)    => "location.href → fetch",
        %(fetch(["/api", location.pathname.split("/")[2]].join("/"));) => "location.href → fetch",
        %(fetch("/api/".concat(location.pathname.split("/")[2]));)     => "location.href → fetch",
      }.each { |code, evidence| cspt_dets(store, code).map(&.evidence).should eq([evidence]), code }
      # The page asks for itself.
      cspt_dets(store, %(fetch(location.href);)).should be_empty
      cspt_dets(store, %(fetch(`${window.location.pathname}?page=2`);)).should be_empty
      # Behind a value of the app, or with a part taken, it does not.
      cspt_dets(store, %(fetch(`${base}/x/${location.pathname}`);)).size.should eq(1)
      cspt_dets(store, %(fetch(`${location.hash.slice(1)}/x`);)).size.should eq(1)
      cspt_dets(store, %(fetch(`${location.pathname.split("/")[2]}/x`);)).size.should eq(1)
    end
  end

  it "counts e.data as postMessage data only in a script with a message listener" do
    with_store do |store|
      cspt_dets(store, %(axios.get("/api/me").then(e=>fetch("/api/org/"+e.data.orgId));)).should be_empty
      dets = cspt_dets(store, %(addEventListener("message",function(e){fetch("/api/org/"+e.data.orgId)});))
      dets.map(&.evidence).should eq(["postMessage data → fetch"])
    end
  end

  it "stays quiet on a source-free request" do
    with_store do |store|
      cspt_dets(store, %(fetch("/api/user/1");)).should be_empty
    end
  end

  it "does not take the page's own origin or Babel's empty string for an app's prefix" do
    with_store do |store|
      {
        %q(fetch(location.origin+location.pathname);),
        %q(fetch("".concat(location.pathname,"?_rsc=1"));),
        %q(fetch("".concat(location.origin).concat(location.pathname,"?page=2"));),
      }.each { |code| cspt_dets(store, code).should be_empty, code }
      cspt_dets(store, %q(fetch("/api".concat(location.pathname));)).size.should eq(1)
      cspt_dets(store, %q(fetch(location.origin+"/api"+location.pathname);)).size.should eq(1)
    end
  end

  it "reads a router hook called the way a bundler writes it" do
    with_store do |store|
      cspt_dets(store, "fetch(`/api/u/${(0,r.useParams)().id}`);").map(&.evidence).should eq(["useParams() → fetch"])
    end
  end

  it "does not take a worker's or a port's message for the window's" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: application/javascript\r\n\r\n",
        target: "/w.js", content_type: "application/javascript",
        body: "self.onmessage=async e=>{self.postMessage(await fetch(e.data.url))};")
      probe_check(Gori::Probe::Passive::Cspt.new, detail).should be_empty
      cspt_dets(store, "n.port1.onmessage=w;axios.get('/api/me').then(e=>axios.get('/api/users/'+e.data.id));").should be_empty
      cspt_dets(store, "window.addEventListener('message',e=>{fetch(e.data.url)});").size.should eq(1)
    end
  end

  it "reads the routers' own parameters and jQuery's load" do
    with_store do |store|
      {
        %q(fetch("/api/u/"+props.match.params.id);)                    => "match.params → fetch",
        %q(fetch("/api/u/"+this.route.snapshot.params.id);)            => "route.snapshot → fetch",
        %q(fetch(`/api/u/${this.route.snapshot.paramMap.get("id")}`);) => "route.snapshot → fetch",
        %q($http.get("/api/u/"+$routeParams.id);)                      => nil,
        %q(fetch("/api/u/"+$stateParams.id);)                          => "$routeParams → fetch",
        %q($("#box").load("/part/"+location.hash.slice(1));)           => "location.hash → jQuery.load",
        %q($("#list").load(location.href+" #list");)                   => nil,
        %q(player.load("/part/"+location.hash.slice(1));)              => nil,
        %q(e.ajax({url:"/api/u/"+location.hash.slice(1)});)            => "location.hash → jQuery.ajax",
        %q(i().getJSON("/api/u/"+location.hash.slice(1),f);)           => "location.hash → jQuery.ajax",
        %q($.ajax({"type":"GET","url":"/u/"+location.hash.slice(1)});) => "location.hash → jQuery.ajax",
        %q($.ajax({"src":"/u/"+location.hash.slice(1)});)              => nil,
        %q(e.get("/api/u/"+location.hash.slice(1));)                   => nil,
        %q(ajax("/api/u/"+location.hash.slice(1));)                    => nil,
        %q(fetch(e+"&q="+location.hash.slice(1));)                     => nil,
        %q(fetch(`${e}&filter[name]=${location.hash.slice(1)}`);)      => nil,
        %q(fetch("/a&b/"+location.hash.slice(1));)                     => "location.hash → fetch",
      }.each { |code, evidence| {code, cspt_dets(store, code).first?.try(&.evidence)}.should eq({code, evidence}) }
    end
  end

  it "passes over the fetch method of an object made on the spot" do
    with_store do |store|
      listen = %q(window.addEventListener("message",e=>{%s});)
      cspt_dets(store, listen % %q(new En(1).fetch("/a/"+e.data.id))).should be_empty
      cspt_dets(store, listen % %q(fetch("/a/"+e.data.id))).size.should eq(1)
    end
  end

  it "hears a message by every way to register for one" do
    with_store do |store|
      {
        %q(window.addEventListener("message",function(e){%s});), %q(window.addEventListener?.("message",function(e){%s});),
        %q(window.onmessage=function(e){%s};), %q(window.attachEvent("onmessage",function(e){%s});),
        %q($(window).on("message",function(e){%s});),
      }.each { |code| cspt_dets(store, code % %q(fetch("/a/"+e.data.id))).size.should eq(1), code }
      cspt_dets(store, %q(function f(e){fetch("/a/"+e.data.id)})).should be_empty
    end
  end

  it "tells jQuery's load of a URL from its load event and from another loader's" do
    with_store do |store|
      {
        %q($("#box").load("/p/"+location.hash.slice(1));), %q(e(t).empty().load("/p/"+location.hash.slice(1));),
        %q((window||self).fetch("/api/"+location.hash.slice(1));),
      }.each { |code| cspt_dets(store, code).size.should eq(1), code }
      {
        %q($(window).load(function(){var h=location.hash.substring(1);$("#"+h).show()});),
        %q(jQuery(window).load(()=>{go(location.hash.slice(1))});),
        %q($(window).load(async e=>{go(location.hash.slice(1))});),
        %q(new T.TextureLoader().load("tex/"+location.hash.slice(1),f);),
      }.each { |code| cspt_dets(store, code).should be_empty, code }
    end
  end
end
