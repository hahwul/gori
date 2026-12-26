require "base64"
require "openssl"
require "random/secure"

module Gori
  module Dom
    # The script a hooked page runs, with the path it reports to.
    #
    # One instance per project session. The path carries a random token, so a page that was never
    # hooked cannot write events, and the script text is constant for the session, so its CSP
    # hash can be computed once and put in a head before the body is seen.
    class Script
      PREFIX = "/__gori_dom/"

      getter path : String
      # The `<script>` element as it goes into a page.
      getter tag : String
      # The CSP source expression that allows exactly this script.
      getter csp_hash : String

      def initialize(token : String = Random::Secure.hex(16))
        @path = "#{PREFIX}#{token}"
        # One line: an inline script of the page's own keeps its line numbers.
        code = SOURCE.lines.map(&.strip).join.gsub("%PATH%", @path)
        @tag = "<script>#{code}</script>"
        digest = OpenSSL::Digest.new("SHA256").update(code).final
        @csp_hash = "'sha256-#{Base64.strict_encode(digest)}'"
      end

      # Whether `path` has the shape of a report path, from this session or an earlier one.
      def self.report_path?(path : String) : Bool
        return false unless path.starts_with?(PREFIX) && path.bytesize == PREFIX.bytesize + 32
        path.to_slice[PREFIX.bytesize..].all? { |b| b.unsafe_chr.ascii_number? || b.unsafe_chr.in?('a'..'f') }
      end

      # Every statement ends in `;` and there is no comment, because the lines are joined.
      #
      # What it must never do is change the page. A wrapper calls the native function with the
      # caller's own arguments, reports before the call (a `document.write` may run script), and
      # swallows only its own errors. It reads a value only when it is already a string or a
      # Trusted Types object, since `toString` on anything else would run page code twice.
      #
      # `n` in `stack(n)` is how many of the hook's own frames sit above the page's: `stack` and its
      # caller, plus the wrapper, plus the closure a setter goes through.
      #
      # A page library may give `Object.prototype` or `Array.prototype` a `toJSON` (Prototype 1.6
      # does), which `JSON.stringify` would call. So each reported row has no prototype, and the
      # arrays around the rows are written by hand.
      #
      # The report URL is absolute: a page's `<base href>` would send a relative one elsewhere.
      # `me0` is the hook's own frame, from which `Report` works out how far it moved the code
      # behind it on the same line.
      #
      # `route` reports the address each time it changes: the path, and a fragment only when it
      # reads as one, by the rule of `PageRoutes.reported`, which reads it again. A query never
      # leaves the page. It listens and wraps nothing, so an old browser without `navigation`
      # reports what `popstate` and `hashchange` say and misses a `pushState`. The document's own
      # path is not reported, since a request fetched it. It runs inside the page's own navigation
      # call, so it uses no regular expression: a match would change the `RegExp.$1` the page may
      # be about to read.
      #
      # A fragment such as `users/5` (`bare`) can also be the name of a heading (`Input/output`), so
      # `place` looks for an element called that. There is none to find before the page has loaded,
      # and that is why `route` runs again then.
      #
      # `eval` and `Function` are left alone: a wrapped `eval` is an indirect one, which runs in
      # another scope. `location` cannot be redefined at all.
      SOURCE = <<-'JS'
        (function(w,d){
        "use strict";
        if(w.__gori_dom)return;
        var O=Object,P=O.getOwnPropertyDescriptor,D=O.defineProperty,me=d.currentScript;
        try{D(w,"__gori_dom",{value:1});}catch(e){}
        try{if(me)me.remove();}catch(e){}
        var L=w.location,U=L.origin+"%PATH%",N=w.navigator,B=N&&N.sendBeacon,F=w.fetch,J=JSON.stringify,X=JSON.parse,Q=w.URLSearchParams;
        var T=w.setTimeout,E=w.Error,S=String,FT=Function.prototype.toString,V=w.ArrayBuffer;
        var me0=S(new E().stack||"").split("\n").filter(function(x){return/:\d+:\d+\)?\s*$/.test(x);})[0]||"";
        var q=O.create(null),qn=0,quiet=0,ls=[],ms=[],timer=0,busy=0,ck="",cs=[];
        var NV=w.navigation,rq=[],rs=O.create(null),rn=0,rd=L.pathname,GI=d.getElementById,GN=d.getElementsByName;
        function cut(s,at){
          if(s.length<=2048)return s;
          var b=at>200?at-200:0;
          return(b?"\u2026":"")+s.slice(b,b+2048);
        }
        function add(a,k,v){
          if(typeof v==="string"&&v.length>3&&!/^(true|false|null|undefined)$/.test(v))a.push([k,v]);
        }
        function dec(s){try{return decodeURIComponent(s.replace(/\+/g," "));}catch(e){return s;}}
        function params(a,k,s){try{new Q(s).forEach(function(v,n){add(a,k+":"+S(n).slice(0,64),v);});}catch(e){}}
        function sources(){
          var h=L.href,k=h+"\n"+ms.length+"\n"+w.name,a,f,r,i;
          if(k===ck)return cs;
          a=[];f=L.hash.slice(1);r=S(d.referrer||"");
          params(a,"query",L.search);
          if(f.indexOf("=")>=0)params(a,"hash",f.replace(/^[^?]*\?/,""));
          add(a,"hash",f);add(a,"hash",dec(f));
          add(a,"query",L.search.slice(1));add(a,"query",dec(L.search.slice(1)));
          for(i=ms.length-1;i>=0;i--)add(a,"message",ms[i]);
          add(a,"window.name",w.name);
          i=r.indexOf("?");if(i>=0)params(a,"referrer",r.slice(i));
          add(a,"referrer",r);
          ck=k;cs=a;
          return a;
        }
        function stack(n){
          var s=S(new E().stack||"").split("\n");
          if(s[0].indexOf("@")<0&&!/^\s*at /.test(s[0]))s.shift();
          return s.slice(n,n+6).join("\n").slice(0,2000);
        }
        function arm(){if(!timer)timer=T.call(w,flush,500);}
        function rec(k,v,n){
          if(busy)return;
          busy=1;
          try{
            if(typeof v!=="string"){
              if(!v||typeof v!=="object"||!w.TrustedHTML||!(v instanceof w.TrustedHTML||v instanceof w.TrustedScript||v instanceof w.TrustedScriptURL))return;
              v=S(v);
            }
            if(!v)return;
            var a=v.length<4||v.length>1e6?[]:sources(),f="",at=0,i,s,x,e;
            for(i=0;i<a.length;i++){at=v.indexOf(a[i][1]);if(at>=0){f=a[i][0];break;}}
            if(!f&&++quiet>300)return;
            s=stack(n||3);
            x=k+"\n"+f+"\n"+L.pathname+"\n"+s.split("\n")[0];
            e=q[x];
            if(e){e.n++;e.v=cut(v,at);e.z=v.length;e.u=L.href.slice(0,2048);}
            else if(qn<100){qn++;q[x]={__proto__:null,k:k,f:f,v:cut(v,at),z:v.length,s:s,u:L.href.slice(0,2048),n:1};}
            arm();
          }catch(e){}finally{busy=0;}
        }
        function listen(h,n){
          try{
            var f=typeof h==="function"?h:h&&h.handleEvent,s,t,i;
            if(typeof f!=="function")return;
            s=stack(n||3);t=FT.call(f).slice(0,4096);
            for(i=0;i<ls.length;i++)if(ls[i].h===t&&ls[i].s===s)return;
            if(ls.length<50){ls.push({s:s,h:t,n:0,o:"",m:"",x:1});arm();}
          }catch(e){}
        }
        function binary(v){return V&&(v instanceof V||V.isView(v));}
        function note(e){
          var v=e.data,c=0,m="",i;
          function leaf(t){
            if(t.length>3){ms.push(t.slice(0,4096));if(ms.length>50)ms.shift();ck="";}
          }
          function walk(k,x){
            if(++c>200)return undefined;
            if(binary(x))return"[binary]";
            if(Array.isArray(x)&&x.length>200)return x.slice(0,200);
            if(typeof x==="string"){leaf(x);return x.slice(0,2048);}
            return x;
          }
          if(typeof v==="string"){
            leaf(v);m=v;
            if(/^\s*[\[{]/.test(v)&&v.length<1e5)try{J(X(v),walk);}catch(x){}
          }else m=S(J(v,walk));
          for(i=0;i<ls.length;i++){ls[i].n++;ls[i].o=S(e.origin).slice(0,512);ls[i].m=cut(m,0);ls[i].x=1;}
          if(ls.length)arm();
        }
        function bare(h){
          var n=h.toLowerCase(),i=n.charAt(0)==="!"?1:0,s=n.indexOf("/"),k;
          if(!(n.charCodeAt(i)>96&&n.charCodeAt(i)<123)||n.indexOf("=")>=0||n.indexOf("%3d")>=0)return"";
          for(k=i;k<s;k++)if("abcdefghijklmnopqrstuvwxyz0123456789_.~-".indexOf(n.charAt(k))<0)return"";
          while(h.charAt(h.length-1)==="/")h=h.slice(0,-1);
          return h.length>s+1?h:"";
        }
        function place(f){
          var n=f;
          try{n=decodeURIComponent(f);}catch(e){}
          return GI.call(d,f)||GI.call(d,n)||GN.call(d,n).length;
        }
        function route(){
          try{
            var p=L.pathname,h=L.hash.slice(1),g,i,k;
            g=["?","#","%3f","%23"];
            for(k=0;k<g.length;k++){i=h.toLowerCase().indexOf(g[k]);if(i>=0)h=h.slice(0,i);}
            i=h.indexOf("&");if(i>=0&&h.lastIndexOf("=")>i)h=h.slice(0,i);
            g=h.split("/");
            if(g.length>1&&(g[0]===""||g[0]==="!")){
              h=g[0];
              for(k=1;k<g.length;k++){
                i=g[k].indexOf(";");
                h+="/"+(i>=0&&g[k].indexOf("=",i)>=0?g[k].slice(0,i):g[k]);
              }
              g=h.toLowerCase().split("%3d").join("=").split("=");
              for(k=1;k<g.length;k++)if(g[k]&&g[k].charAt(0)!=="/"||g[0].split("/").length<3)h="";
              if(h.length>1&&h!=="!/")p+="#"+h;
            }else if(g.length>1&&bare(h)&&d.readyState!=="loading"&&!place(L.hash.slice(1)))p+="#"+bare(h);
            if(p===rd||rs[p]||rn>=200||p.length>2048)return;
            rs[p]=1;rn++;rq.push(p);arm();
          }catch(e){}
        }
        function send(s){
          var ok=false;
          try{ok=B&&B.call(N,U,s);}catch(e){}
          if(!ok&&F)try{F.call(w,U,{method:"POST",body:s,credentials:"omit"}).catch(function(){});}catch(e){}
        }
        function flush(){
          var e="",l="",en=0,ln=0,p=q,k,i,o;
          function out(){
            if(en||ln)send('{"t":'+J(me0.slice(0,2048))+',"e":['+e+'],"l":['+l+"]}");
            e=l="";en=ln=0;
          }
          timer=0;q=O.create(null);qn=0;
          try{
            for(k in p){e+=(en?",":"")+J(p[k]);if(++en===5)out();}
            for(i=0;i<ls.length;i++){
              o=ls[i];
              if(!o.x)continue;
              l+=(ln?",":"")+J({__proto__:null,s:o.s,h:o.h,n:o.n,o:o.o,m:o.m,u:L.href.slice(0,2048)});
              o.n=0;o.x=0;
              if(++ln===3)out();
            }
            out();
          }catch(x){}
          try{
            for(i=0;i<rq.length;){
              for(k=0,e="";k<20&&i<rq.length;k++,i++)e+=(k?",":"")+J(rq[i]);
              send('{"d":'+J(rd)+',"r":['+e+"]}");
            }
          }catch(x){}
          rq=[];
        }
        function put(o,p,g){
          try{
            var x=o&&P(o,p),f=x&&x.value;
            if(typeof f!=="function")return;
            x.value=g(f);
            D(x.value,"name",{value:p,configurable:true});
            D(x.value,"length",{value:f.length,configurable:true});
            D(o,p,x);
          }catch(e){}
        }
        function set(o,p,g){
          try{
            var x=o&&P(o,p),f=x&&x.set;
            if(!f)return;
            x.set=function(v){g(v);return f.call(this,v);};
            D(o,p,x);
          }catch(e){}
        }
        function proto(n){return w[n]&&w[n].prototype;}
        function sink(n,p,k){set(proto(n),p,function(v){rec(k,v,4);});}
        w.addEventListener("message",function(e){try{note(e);}catch(x){}},true);
        w.addEventListener("pagehide",flush,true);
        try{
          if(NV&&"oncurrententrychange" in NV)NV.addEventListener("currententrychange",route);
          else ["popstate","hashchange"].forEach(function(n){w.addEventListener(n,route,true);});
          d.addEventListener("DOMContentLoaded",route);
        }catch(e){}
        route();
        sink("Element","innerHTML","innerHTML");
        sink("Element","outerHTML","outerHTML");
        sink("ShadowRoot","innerHTML","innerHTML");
        sink("HTMLIFrameElement","srcdoc","iframe.srcdoc");
        sink("HTMLScriptElement","src","script.src");
        sink("HTMLScriptElement","text","script.text");
        put(proto("Element"),"insertAdjacentHTML",function(f){return function(p,v){rec("insertAdjacentHTML",v);return f.apply(this,arguments);};});
        put(proto("Element"),"setHTMLUnsafe",function(f){return function(v){rec("setHTMLUnsafe",v);return f.apply(this,arguments);};});
        put(proto("Range"),"createContextualFragment",function(f){return function(v){rec("createContextualFragment",v);return f.apply(this,arguments);};});
        ["write","writeln"].forEach(function(n){
          ["Document","HTMLDocument"].forEach(function(t){
            put(proto(t),n,function(f){return function(){
              var s="",i;
              for(i=0;i<arguments.length;i++)if(typeof arguments[i]==="string")s+=arguments[i];
              rec("document."+n,s||arguments[0]);
              return f.apply(this,arguments);
            };});
          });
        });
        ["setTimeout","setInterval"].forEach(function(n){
          put(w,n,function(f){return function(c){if(typeof c!=="function")rec(n,c);return f.apply(this,arguments);};});
        });
        put(proto("EventTarget"),"addEventListener",function(f){return function(t,h){
          if(t==="message"&&(this===w||this===undefined||this===null))listen(h);
          return f.apply(this,arguments);
        };});
        set(w,"onmessage",function(h){listen(h,4);});
        })(window,document);
        JS
    end
  end
end
