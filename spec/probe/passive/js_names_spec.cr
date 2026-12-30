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
        %(const q=new URLSearchParams(location.search).get("q");\nconst html=`<b class=${c}>${q}</b><i>${n}</i>`;\nel.innerHTML=html;),
        %(const next=new URL(location.href).searchParams.get("next");\nbtn.addEventListener("click",()=>{location.href=next});),
        "let n;\nn=location.hash.substring(1);\nsetTimeout(function(){eval(n)},1);",
        "const n=location.hash.slice(1);\nconsole.log(n);\ninput.value=n;\n$(\"#o\").html(n);",
        %(if(n=new URLSearchParams(location.search),r=Number(n.get("a")),o=String(n.get("b")),r)el.innerHTML='<img src="//x/?b='+o+'">';),
        %(const n=new URLSearchParams(location.search).get("next");\nconst u=n+"?ok=1";\nlocation.href=u;),
        %(const h=new URLSearchParams(location.search).get("host");\nconst u=`https://${h}/login`;\nlocation.href=u;),
        %(const t=window.location.search.match(/\\?from=(.*?)(?=&|$)/);t?window.location=t[1]:refresh()),
        %(const u=new URLSearchParams(location.search).get("page");\n$.get(u,t=>el.innerHTML=t);),
      }.each { |code| {code, found(store, DOM, code).size}.should eq({code, 1}) }
    end
  end

  it "follows a URL that is taken apart, and its parameters as an object" do
    with_store do |store|
      query = "new URLSearchParams(location.search)"
      {
        "const { searchParams } = new URL(window.location.href);\nconst next = searchParams.get(\"next\");\nif (next) {\n  window.location.href = next;\n}",
        %(let e=1,{searchParams:t}=new URL(window.location.href);const n=t.get("next");n&&(location.href=n)),
        %(const u=new URL(location.href);const{searchParams:p}=u;el.innerHTML=p.get("q");),
        "const {hash}=new URL(location.href);el.innerHTML=hash.slice(1);",
        "const params=Object.fromEntries(#{query});el.innerHTML=params.name;",
        "const params = Object.fromEntries(#{query}.entries());\nif (params.next) window.location.href = params.next;",
        %(const params=Object.fromEntries(#{query});el.innerHTML=params["name"];),
        %(const {next:n="/",q}=Object.fromEntries(#{query});location.replace(n);),
        "function getParams(){return Object.fromEntries(#{query})}\nlocation.href=getParams().next;",
        "const p=qs.parse(location.search,{ignoreQueryPrefix:!0});location.href=p.next;",
        "const {redirect}=queryString.parse(location.search);if(redirect)window.location.assign(redirect);",
        "const c=JSON.parse(decodeURIComponent(location.hash.slice(1)));el.innerHTML=c.html;",
      }.each { |code| {code, found(store, DOM, code).size}.should eq({code, 1}) }
      {
        "const {origin,pathname}=new URL(location.href);location.href=origin+pathname;",
        %(const {searchParams:p}=new URL(location.href);const n=p.get("next");if(n&&n.startsWith("/"))location.href=n;),
        %(const {searchParams:p}=new URL(link.href);el.innerHTML=p.get("q");),
        %(const {searchParams:p}=new URL(location.href);p.set("page",2);location.href="/list?"+p.toString();),
        %(const params=Object.fromEntries(#{query});if(params.next&&params.next.startsWith("/"))location.href=params.next;),
        "const params=Object.fromEntries(#{query});el.textContent=params.q;el.innerHTML=TABS[params.tab];",
        "const o=Object.fromEntries(new FormData(form));el.innerHTML=o.name;",
        "const c=JSON.parse(text);el.innerHTML=c.html;",
        "const p=qs.parse(location.search);if(ALLOWED.includes(p.next))location.href=p.next;",
        %(const p=qs.parse(location.search);location.href="/list?"+qs.stringify({...p,page:2});),
        %(const p=qs.parse(location.search);el.innerHTML="Page "+Number(p.page);),
      }.each { |code| {code, found(store, DOM, code)}.should eq({code, [] of String?}) }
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
        "if(allowed.indexOf(n)<0)return;\nlocation.href=n;", "isLocal(n)&&(location.href=n);", "if(isLocal(n)&&ready){location.href=n}",
        "if(!n||!isLocal(n)||n.length>200)return;\nlocation.href=n;", "/^\\/\\w/.test(n)&&(location.href=n);", "let u;\nu=new URL(n);\nif(u.host===location.host)location.href=n;",
        %(if((n||"").startsWith("/"))location.href=n;), %(const d=n&&n[0]==="/"?n:"/";\nlocation.href=d;),
        # The answer is kept, and asked about later.
        "const ok=/^[a-z]+$/.test(n);\nif(!ok)return;\nel.innerHTML=n;", "const i=TABS.indexOf(n);\nif(i<0)return;\nel.innerHTML=n;",
        "r=(0,o.isSafeUrl)(n);r&&(location.href=n)", "a.href=n;\nif(a.host!==location.host)return;\nlocation.href=n;",
        %(const host=n.split("/")[2];\nif(host!==location.host)return;\nlocation.href=n;),
        # Made harmless on the way.
        "el.innerHTML=parseInt(n)+1;", "el.innerHTML=escapeHtml(n);", "const t=escapeHtml(n);\nel.innerHTML=t;",
        "const t=n.replace(/</g,'&lt;');\nel.innerHTML=t;", "const t=parseInt(n);\nel.innerHTML=t;", "const t=+n;\nel.innerHTML=t;", %(el.innerHTML=n=="a"?"x":"y";),
        # Behind a path of the script's own, or for what a server answers.
        %(location.href=to+"&state="+n;), %(location.href=to+(to.indexOf("?")>0?"&":"?")+n;), %(location.href="app://open?code="+n;),
        %(location.href=update(location.href,"page",n);), "location.href=getSafeRedirect(n);", "location.href=location.origin+this.root+\"#\"+n;",
        %(fetch("/find?q="+n).then(r=>r.text()).then(t=>el.innerHTML=t);), %(el.innerHTML=await(await fetch("/find?q="+n)).text();),
        "api.find(n).then(r=>el.innerHTML=r.html);", "el.innerHTML=await api.find(n);", %($.get("/find?q="+n).done(d=>$("#r").html(d));),
        # Picks an element, or counts.
        %($("#"+n).html(data);), %($("#a").attr("href","/join?ref="+n).html("Join");), "r=document.getElementById(n),i=o(e),r.innerHTML=i;",
        %(el.innerHTML=document.getElementById(n+"-tpl").innerHTML;), %(el.innerHTML="Page "+(n-1);), "el.innerHTML=Math.ceil(n/10);", "const p=n|0;\nel.innerHTML=p;",
        "el.innerHTML=new Date(n).toLocaleDateString();", %(el.innerHTML=t("title",n);), "el.innerHTML=stripTags(n);",
        %(const d=n||p?"a":"b";\nel.innerHTML=d;), %(const d=n+""==="x";\nel.innerHTML=d;),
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
        "items.map(({html:t})=>{el.innerHTML=t});", "Object.entries(o).map(([k,t])=>{el.innerHTML=t});", "function f(t='a'){el.innerHTML=t}", "f=(...t)=>{el.innerHTML=t};",
        "function f(e){const{html:t}=e;el.innerHTML=t}", "let i=x(),[t,n]=(0,r.useState)(1);el.innerHTML=t;", "for(const {html:t} of o)el.innerHTML+=t;", "for(t of o)el.innerHTML+=t;",
        "try{x()}catch({message:t}){el.innerHTML=t}", "function a(){function t(e){return e}el.innerHTML=t(5)}",
        "t='a';\nel.innerHTML=t;", "el.innerHTML=o.t;", "el.innerHTML=tpl({t:1});",
      }.each { |code| {code, found(store, DOM, t + code)}.should eq({code, [] of String?}) }
      found(store, DOM, "function a(){var t=location.hash.slice(1);go(t)}\nfunction b(){var t=x();el.innerHTML=t}").should be_empty
      {"items.map(function(e){el.innerHTML=t});", "items.map(({a,b})=>{el.innerHTML=t});", "log([t]);\nel.innerHTML=t;", "items.map(t=>{a(t)});\nel.innerHTML=t;"}.each do |code|
        found(store, DOM, t + code).should eq(["location.hash → innerHTML"]), code
      end
    end
  end

  it "takes the page's own URL and query, sent on whole, for where the visitor is already" do
    with_store do |store|
      {
        %(const p=new URLSearchParams(location.search);\np.set("page",2);\nlocation.href="/list?"+p.toString();), %(const q=location.search;\nlocation.href="/login"+q;),
        %(const u=new URL(location.href);\nu.searchParams.set("a","b");\nlocation.href=u.toString();), %(const u=new URL(location.href);\nlocation.href=u.href;),
        %(const u=new URL(location.href);\nu.searchParams.delete("t");\nlocation.replace(u.pathname+u.search);), "const u=new URL(location.href);\nwindow.open(`${base}${u.pathname}${u.search}${u.hash}`);",
        %(var u=location.href.split("//")[1];\nlocation.href="https://"+u;), %(var h=location.href.split("/")[2];\nlocation.href="https://"+h+"/login";),
        %(const q=location.search;\nlocation.href=(0,i.go)("/"+lang+q);), "let a=`${location.pathname}${location.search}${location.hash}`,c=b?a:'/home';location.assign(e(c,u));", %(var l=document.location;\ndocument.write("<img src='"+l.protocol+"//t.test/p.gif?"+l.host+"'>");),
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

  it "knows a parameter that is asked for again after a look at it" do
    with_store do |store|
      p = "const p=new URLSearchParams(location.search);\n"
      {
        %(if(isLocal(p.get("next")))location.href=p.get("next");), %(const t=["a","b"].includes(p.get("t"))?p.get("t"):"a";\nel.innerHTML=t;),
        %(if(p.get("t")==="a"||p.get("t")==="b"){el.innerHTML=p.get("t")}),
      }.each { |code| {code, found(store, DOM, p + code)}.should eq({code, [] of String?}) }
      ["if(isLocal(p.get('next')))el.innerHTML=p.get('html');", "if(p.get('next'))location.href=p.get('next');"].each do |code|
        found(store, DOM, p + code).size.should eq(1), code
      end
      reader = "function getParam(k){return new URLSearchParams(location.search).get(k)}\n"
      found(store, DOM, %(#{reader}if(isLocal(getParam("next")))location.href=getParam("next");)).should be_empty
      # Asked about another URL, and with a value to fall back to.
      found(store, DOM, %(#{READERS["getParam"]}\nel.innerHTML=getParam("v",link.href);)).should be_empty
      found(store, DOM, %(#{READERS["getParam"]}\nel.innerHTML=getParam("v","none");)).size.should eq(1)
    end
  end

  it "goes on with a variable that is given itself, a default or another one of its name in a block" do
    with_store do |store|
      q = "const p=new URLSearchParams(location.search);\nlet q=p.get('q');\n"
      [
        "q=q.trim();\nel.innerHTML=q;", "q=q||'none';\nel.innerHTML=q;", "if(q==null){q=''}\nel.innerHTML=q;", "if(!q)q='';\nel.innerHTML=q;", "q||(q='x');el.innerHTML=q;",
        "items.forEach(function(){const q=1;log(q)});\nel.innerHTML=q;", "if(x){let q=2;log(q)}\nel.innerHTML=q;", "if(null!=q)el.innerHTML=q;", "el.innerHTML='<p>'.concat(null!=q?q:'','</p>');",
        "if(location.hostname==='localhost'){debug=true}\nel.innerHTML='Results for '+q;",
      ].each { |code| {code, found(store, DOM, q + code).size}.should eq({code, 1}) }
      [
        "q=escapeHtml(q);\nel.innerHTML=q;", "q=esc(q),el.innerHTML=q;", "q=q.replace(/</g,'&lt;');\nel.innerHTML=q;", "q=parseInt(q,10);\nel.innerHTML=q;", "q=ALLOWED.includes(q)?q:'a';\nel.innerHTML=q;",
        "q='a';\nel.innerHTML=q;", "if(!ok){q='a'}\nel.innerHTML=q;", "{const q='x';el.innerHTML=q}", "function f(){var q=1;el.innerHTML=q}", "if(!isLocal(q)){q='a'}\nel.innerHTML=q;",
        # A look at it.
        "if(q.match(/[<>]/))return;\nel.innerHTML=q;", "if(!q||!q.match(/^[a-z]+$/))return;\nel.innerHTML=q;", "if(q&&TABS.some(a=>q.startsWith(a))){el.innerHTML=q}", "if(TABS.some(re=>q.match(re))){el.innerHTML=q}",
        "const ok=TABS.some(a=>q.indexOf(a)===0);\nif(!ok)return;\nel.innerHTML=q;", "a.href=q;\nif(location.host!==a.host)return;\nel.innerHTML=q;",
        # jQuery looks for it.
        "$('#list').children().not(q).html('x');", "$('#c').html($('#tpl').find(q).html());", "const t='#'+q;\n$(t).html('x');",
      ].each { |code| {code, found(store, DOM, q + code)}.should eq({code, [] of String?}) }
      # The flag of a pattern.
      found(store, DOM, "var g=location.hash.slice(1);\nel.innerHTML=s.replace(/\\n/g,'<br>');").should be_empty
    end
  end

  it "knows more of the usual readers of a parameter" do
    with_store do |store|
      [
        "function getQuery(n){var r=location.search.substr(1).match(new RegExp('(^|&)'+n+'=([^&]*)(&|$)'));if(r!=null)return unescape(r[2]);return null}\nel.innerHTML=getQuery('q');",
        "function getQuery(n){return decodeURIComponent((new RegExp('[?|&]'+n+'=([^&;]+?)(&|#|;|$)').exec(location.search)||[null,''])[1].replace(/\\+/g,'%20'))||null}\nel.innerHTML=getQuery('q');",
        "var s=location.href;\nvar url=new URL(s);\nvar c=url.searchParams.get('c');\nel.innerHTML=c;",
      ].each { |code| {code, found(store, DOM, code).size}.should eq({code, 1}) }
      found(store, CSPT, "const h=location.hash;\nfetch('/partials/'+h.slice(1)+'.html');").should eq(["location.hash → fetch"])
      found(store, CSPT, "var s=location.search;\nfetch('/api/pages/'+s.split('id=')[1]);").size.should eq(1)
    end
  end

  it "reads what a pattern takes out, unless that is a number or a word" do
    with_store do |store|
      {
        "var m=/[?&]q=([^&]*)/.exec(location.search);\nif(m)el.innerHTML=decodeURIComponent(m[1]);", "const m=location.hash.match(/^#q=(.+)$/);\nif(m)el.innerHTML=m[1];",
        %(function getQS(k){var m=new RegExp("[?&]"+k+"=([^&]*)").exec(location.search);return m&&decodeURIComponent(m[1])}\nel.innerHTML=getQS("q");),
      }.each { |code| {code, found(store, DOM, code).size}.should eq({code, 1}) }
      {
        "var m=location.search.match(/[?&]page=(\\d+)/);\nif(m)el.innerHTML=m[1];", "var m=/lang=([a-z\\-]+)/.exec(location.search);\nif(m)el.innerHTML=m[1];",
        "var m=location.hash.match(/^#([0-9a-f-]{36})$/);\nif(m)el.innerHTML=m[1];",
        # The `=` in the pattern names no variable.
        "var m=/[?&]q=([^&]*)/.exec(location.search);\nel.innerHTML=q;",
      }.each { |code| {code, found(store, DOM, code)}.should eq({code, [] of String?}) }
    end
  end

  it "finds the path of a request that a variable builds" do
    with_store do |store|
      id = %(const id=new URLSearchParams(location.search).get("id");\n)
      {
        %(fetch("/api/users/"+id);), "fetch(`/api/users/${id}/posts`).then(r=>r.json());", %($.ajax({url:"/api/"+id,success:function(){}});),
        %(const url="/api/users/"+id;\nfetch(url);), "const url=`${API}/users/${id}/posts`;\nfetch(url).then(r=>r.json());",
        %(var x=new XMLHttpRequest();\nx.open("GET","/api/"+id);), %(if(!id)return;\nfetch("/api/users/"+id);),
      }.each { |code| {code, found(store, CSPT, id + code).size}.should eq({code, 1}) }
      {
        %(fetch("/api/users/"+encodeURIComponent(id));), %(fetch("/api/users?id="+id);), "fetch(`/api/users?id=${id}`);", %(fetch("/api/users",{method:"POST",body:id});),
        %(fetch("/api/users/"+parseInt(id));), %(if(!/^\\d+$/.test(id))return;\nfetch("/api/users/"+id);), "fetch(ROUTES[id]);",
        %(const url="/api/users?id="+id;\nfetch(url);), %(fetch(build("/users",{id:id}));), %(const load=async({id})=>{await fetch("/api/users/"+id)};),
      }.each { |code| {code, found(store, CSPT, id + code)}.should eq({code, [] of String?}) }
      found(store, CSPT, %(const q=location.search;\nfetch("/api/list"+q);)).should be_empty
      found(store, CSPT, "const u=new URL(location.href);\nfetch(u.pathname+u.search);").should be_empty
      found(store, CSPT, %(var q="?url="+location.href;\nfetch("/collect"+q);)).should be_empty
      found(store, DOM, id + %(const url="/api/users/"+id;\n$.get(url,t=>el.innerHTML=t);\nlocation.href=url;)).should be_empty
    end
  end

  it "stays cheap on a script of nothing but values given back and names given on" do
    with_store do |store|
      {
        "if(a){return location.hash;" * 9_000, "{" * 2_000 + "return location.hash;" * 12_000, "var a=location.hash.slice(1);" + "function a(a){a};" * 14_000,
        "var b00000=location.hash.slice(1);" + (0...15_000).join { |i| "b#{(i + 1).to_s.rjust(5, '0')}=b#{i.to_s.rjust(5, '0')};" },
        # A name that is another one in each block, and each arrow, around it.
        "function abc(){return location.hash}function z(abc){" + "y{" * 4_000 + "abc;" * 2_000, "x=location.hash.slice(1);function z(x){" * 16 + "y{" * 2_000 + "x;" * 4_000,
        "function abc(){return location.hash}" + ("(" + "abc," * 47) * 80 + ")=>" * 80,
        # Calls inside of each other that never close.
        ('a'..'t').join { |c| "function ab#{c}(){return location.hash}" } + ('a'..'t').join { |c| "ab#{c}(" } * 16 + "f(" * 7_000,
        (0...16).join { |i| "a#{i}=location.hash;" } + "y{" * 1_000 + (0...16).join { |i| "a#{i};" } * 16,
      }.each { |code| {code[0, 60], Time.measure { found(store, DOM, "#{code}el.innerHTML=x;") } < 400.milliseconds}.should eq({code[0, 60], true}) }
      page = "<html><body>#{"<script>x=location.hash.slice(1);function z(x){#{"y{" * 1_000}#{"x;" * 1_000}</script>" * 40}</body></html>"
      flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/", content_type: "text/html", body: page)
      Time.measure { probe_check(DOM, flow) }.should be < 600.milliseconds
    end
  end

  it "follows the location and its parts under names of the script's own" do
    with_store do |store|
      {
        "const{search:e}=window.location,t=new URLSearchParams(e).get(\"next\");t&&(window.location.href=t);"        => "location.search → location assignment",
        "const { search } = window.location;\nconst n = new URLSearchParams(search).get(\"n\");\nlocation.href = n;" => "location.search → location assignment",
        "const{hash:e}=window.location;el.innerHTML=decodeURIComponent(e.slice(1));"                                 => "location.hash → innerHTML",
        "const l=window.location;el.innerHTML=decodeURIComponent(l.hash.slice(1));"                                  => "location.hash → innerHTML",
      }.each { |code, evidence| {code, found(store, DOM, code)}.should eq({code, [evidence]}) }
      {
        # A router's location, another part of it, and a name that is given something else in between.
        "const{hash:e}=useThing();el.innerHTML=decodeURIComponent(e.slice(1));", "const{host:e}=window.location;el.innerHTML=e;",
        "let l=window.location;l=other;el.innerHTML=decodeURIComponent(l.hash.slice(1));",
      }.each { |code| {code, found(store, DOM, code)}.should eq({code, [] of String}) }
    end
  end
end
