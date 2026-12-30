require "../../spec_helper"
require "../../support/probe_harness"

# The evidence of a client rule's findings in one script.
private def found(store, rule : Gori::Probe::Passive::Rule, code : String) : Array(String?)
  probe_check(rule, probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/a.js",
    content_type: "application/javascript", body: code)).map(&.evidence)
end

private DOM  = Gori::Probe::Passive::DomXss.new
private CSPT = Gori::Probe::Passive::Cspt.new

# A script's own readers of the URL, as they are copied from answer to answer.
private READERS = {
  "getParameterByName" => %q(function getParameterByName(name){ name=name.replace(/[\[]/,"\\[").replace(/[\]]/,"\\]"); var regex=new RegExp("[\\?&]"+name+"=([^&#]*)"),results=regex.exec(location.search); return results===null?"":decodeURIComponent(results[1].replace(/\+/g," ")); }),
  "getParam"           => %q(function getParam(name, url) { if (!url) url = window.location.href; var regex = new RegExp("[?&]" + name + "(=([^&#]*)|&|#|$)"), results = regex.exec(url); if (!results) return null; if (!results[2]) return ''; return decodeURIComponent(results[2].replace(/\+/g, " ")); }),
  "getUrlParameter"    => %q(var getUrlParameter = function getUrlParameter(sParam) { var sPageURL = window.location.search.substring(1), sURLVariables = sPageURL.split('&'), sParameterName, i; for (i = 0; i < sURLVariables.length; i++) { sParameterName = sURLVariables[i].split('='); if (sParameterName[0] === sParam) { return sParameterName[1] === undefined ? true : decodeURIComponent(sParameterName[1]); } } };),
  "arrow"              => "const arrow = n => new URLSearchParams(window.location.search).get(n);",
  "block"              => "const block = (n) => {\n const p = new URLSearchParams(window.location.search);\n return p.get(n);\n};",
}

describe "Gori::Probe::Passive::JsScan.with_names" do
  it "follows what is taken out of the URL through the variables it is kept in" do
    with_store do |store|
      {
        "location.hash → location assignment"       => "var h=location.hash;\nif(h){location.href=h.slice(1);}",
        "location.hash → innerHTML"                 => "var h=location.hash.slice(1);\nel.innerHTML=h;",
        "location.search → location assignment"     => %(const p=new URLSearchParams(location.search);\nconst n=p.get("next");\nif (n) location.href=n;),
        "location.search → innerHTML"               => %(const p=new URLSearchParams(window.location.search);\nel.innerHTML=p.get("name");),
        "location.href → insertAdjacentHTML"        => %(const u=new URL(location.href);\nel.insertAdjacentHTML("beforeend",`<p>${u.searchParams.get("m")}</p>`);),
        "location.href → innerHTML"                 => %(var p=location.href.split("q=")[1];\nel.innerHTML=unescape(p);),
        "document.location → location assignment"   => %(t=new URL(document.location).searchParams.get("to");t&&(window.location=t)),
        "location.hash → setTimeout/setInterval"    => "var c=location.hash.substr(1);\nsetTimeout(c,10);",
        "location.search → location.replace/assign" => %(var h=new URLSearchParams(location.search).get("u")||"/home";\nlocation.replace(h);),
      }.each { |evidence, code| {code, found(store, DOM, code)}.should eq({code, [evidence]}) }
      {
        %(const p=new URLSearchParams(location.search);\nconst u=p.has("next")?p.get("next"):"/";\nlocation.href=u;),
        %(const q=new URLSearchParams(location.search).get("q");\nconst html="<b>"+q+"</b>";\nel.innerHTML=html;),
        %(const q=new URLSearchParams(location.search).get("q");\nconst html=`<b>${q}</b>`;\nel.innerHTML=html;),
        %(const next=new URL(location.href).searchParams.get("next");\nbtn.addEventListener("click",()=>{location.href=next});),
        "let n;\nn=location.hash.substring(1);\nsetTimeout(function(){eval(n)},1);",
        "const n=location.hash.slice(1);\nconsole.log(n);\ninput.value=n;\n$(\"#o\").html(n);",
        %(const t=window.location.search.match(/\\?from=(.*?)(?=&|$)/);t?window.location=t[1]:refresh()),
        %(const u=new URLSearchParams(location.search).get("page");\n$.get(u,t=>el.innerHTML=t);),
      }.each { |code| {code, found(store, DOM, code).size}.should eq({code, 1}) }
    end
  end

  it "stops where the script looks at the value" do
    with_store do |store|
      n = %(const n=new URLSearchParams(location.search).get("next");\n)
      {
        %(if(n&&n.startsWith("/")){location.href=n}), "if(!isLocal(n))return;\nlocation.href=n;", "isLocal(n,true)&&(location.href=n);",
        "return!n||!H(n)?(location.replace(`/`),!1):(location.replace(n),!1)",
        "const u=new URL(n,location.origin);\nif(u.origin===location.origin)location.href=n;", %(if(["a","b"].includes(n)){el.innerHTML=n}),
        "el.innerHTML=TABS[n];", "if(/^\\w+$/.test(n))el.innerHTML=n;", %(if(n==="home")location.href=n;), "if(n in PAGES)location.href=n;",
        "if(allowed.indexOf(n)<0)return;\nlocation.href=n;",
        # Made harmless on the way.
        "el.innerHTML=parseInt(n)+1;", "el.innerHTML=escapeHtml(n);", "const t=escapeHtml(n);\nel.innerHTML=t;",
        "const t=n.replace(/</g,'&lt;');\nel.innerHTML=t;", "const t=parseInt(n);\nel.innerHTML=t;", "const t=+n;\nel.innerHTML=t;", %(el.innerHTML=n=="a"?"x":"y";),
        # Behind a path of the script's own, or for what a server answers.
        %(location.href="/item?id="+n;), %($.get("/find?q="+n,t=>el.innerHTML=t);),
        %(fetch("/find?q="+encodeURIComponent(n)).then(r=>r.text()).then(t=>{el.innerHTML=t});),
      }.each { |code| {code, found(store, DOM, n + code)}.should eq({code, [] of String?}) }
    end
  end

  it "knows another variable of the same name" do
    with_store do |store|
      t = "var t=location.hash.slice(1);\n"
      {
        "function f(t){el.innerHTML=t}", "items.map(t=>{el.innerHTML=t});", "items.map(t=>el.innerHTML=t);", "items.map((t,i)=>el.innerHTML=t);",
        "t='a';\nel.innerHTML=t;", "el.innerHTML=o.t;", "el.innerHTML=tpl({t:1});",
      }.each { |code| {code, found(store, DOM, t + code)}.should eq({code, [] of String?}) }
      found(store, DOM, "function a(){var t=location.hash.slice(1);go(t)}\nfunction b(){var t=x();el.innerHTML=t}").should be_empty
      found(store, DOM, "#{t}items.map(function(e){el.innerHTML=t});").should eq(["location.hash → innerHTML"])
    end
  end

  it "takes the page's own URL and query, sent on whole, for where the visitor is already" do
    with_store do |store|
      {
        %(const p=new URLSearchParams(location.search);\np.set("page",2);\nlocation.href="/list?"+p.toString();), %(const q=location.search;\nlocation.href="/login"+q;),
        %(const u=new URL(location.href);\nu.searchParams.set("a","b");\nlocation.href=u.toString();), %(const u=new URL(location.href);\nlocation.href=u.href;),
        %(var u=location.href;\nif(u.indexOf("http:")==0)location.href=u.replace("http:","https:");), "const u=location.href;\n$.get(u,h=>el.innerHTML=h);",
      }.each { |code| {code, found(store, DOM, code)}.should eq({code, [] of String?}) }
    end
  end

  it "follows the script's own readers of a parameter" do
    with_store do |store|
      READERS.each do |name, reader|
        found(store, DOM, %(#{reader}\nel.innerHTML = "Results for " + #{name}("q");)).size.should eq(1), name
        found(store, DOM, %(#{reader}\nvar q = #{name}("next");\nif (q) {\n  window.location.href = q;\n})).size.should eq(1), name
        found(store, DOM, %(#{reader}\nvar q = #{name}("next");\nif (q === "home") {\n  window.location.href = q;\n})).should be_empty, name
        found(store, DOM, %(#{reader}\nlocation.href = "/?a=" + #{name}("b");\nel.innerHTML = #{name}("c") === "1" ? "a" : "b";)).should be_empty, name
        found(store, CSPT, %(#{reader}\nfetch("/api/users/" + #{name}("id"));)).size.should eq(1), name
      end
    end
  end

  it "finds the path of a request that a variable builds" do
    with_store do |store|
      id = %(const id=new URLSearchParams(location.search).get("id");\n)
      {
        %(fetch("/api/users/"+id);), "fetch(`/api/users/${id}/posts`).then(r=>r.json());", %($.ajax({url:"/api/"+id,success:function(){}});),
        %(var x=new XMLHttpRequest();\nx.open("GET","/api/"+id);), %(if(!id)return;\nfetch("/api/users/"+id);),
      }.each { |code| {code, found(store, CSPT, id + code).size}.should eq({code, 1}) }
      {
        %(fetch("/api/users/"+encodeURIComponent(id));), %(fetch("/api/users?id="+id);), "fetch(`/api/users?id=${id}`);", %(fetch("/api/users",{method:"POST",body:id});),
        %(fetch("/api/users/"+parseInt(id));), %(if(!/^\\d+$/.test(id))return;\nfetch("/api/users/"+id);), "fetch(ROUTES[id]);",
      }.each { |code| {code, found(store, CSPT, id + code)}.should eq({code, [] of String?}) }
      found(store, CSPT, %(const q=location.search;\nfetch("/api/list"+q);)).should be_empty
    end
  end

  it "stays cheap on a script of nothing but values given back and names given on" do
    with_store do |store|
      {
        "if(a){return location.hash;" * 9_000, "{" * 2_000 + "return location.hash;" * 12_000, "var a=location.hash.slice(1);" + "function a(a){a};" * 14_000,
        "var b00000=location.hash.slice(1);" + (0...15_000).join { |i| "b#{(i + 1).to_s.rjust(5, '0')}=b#{i.to_s.rjust(5, '0')};" },
      }.each { |code| Time.measure { found(store, DOM, "#{code}el.innerHTML=x;") }.should be < 400.milliseconds }
    end
  end
end
