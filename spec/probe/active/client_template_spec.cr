require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private PAGE = "Content-Type: text/html\r\n"

private def run(target = "/shop?q=lamp", type = PAGE, status = "200 OK", &page : String -> String) : Array({String, Gori::Store::Severity, String, String})
  hits = [] of {String, Gori::Store::Severity, String, String}
  origin = ProbeSimOrigin.new(->(req : String) do
    query = URI::Params.parse(req.lines.first.split(' ')[1].partition('?')[2])
    {status, type, page.call(HTML.escape(query["q"]? || ""))}
  end)
  with_store do |store|
    detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n#{PAGE}\r\n", target: target, body: "<p>lamp</p>")
    hits = probe_run_only("ssti", detail, origin).map { |hit| {hit.code, hit.severity, hit.title, hit.evidence.to_s} }
  end
  hits
end

private def flagged?(&page : String -> String) : Bool
  !run(&page).empty?
end

private MEDIUM = Gori::Store::Severity::Medium

describe Gori::Probe::Active::ClientTemplate do
  it "flags a value within an AngularJS application, in text and in an attribute" do
    run { |value| %(<html ng-app><body><h1>Results for #{value}</h1></body></html>) }
      .should eq([{"client_template_injection", MEDIUM, "Client-side template injection (AngularJS evaluates the value)", "q (query)"}])
    flagged? { |value| %(<div data-ng-app="shop"><input value="#{value}"></div>) }.should be_true
    flagged? { |value| %(<body><p>#{value}</p><script>angular.bootstrap(document, ["shop"])</script></body>) }.should be_true
  end

  it "flags a value in the text of a Vue application" do
    vue = "Client-side template injection (Vue evaluates the value)"
    run { |value| %(<main v-cloak><h1>#{value}</h1></main>) }.map(&.[2]).should eq([vue])
    run { |value| %(<div id="shop"><h1>#{value}</h1></div><script>new Vue({ el: '#shop' })</script>) }.map(&.[2]).should eq([vue])
    run { |value| %(<div id=shop><h1>#{value}</h1></div><script>Vue.createApp(App).mount("#shop")</script>) }.map(&.[2]).should eq([vue])
    run { |value| %(<div id="app"><h1>#{value}</h1><ul><li v-for="i in items"></li></ul></div><script src=app.js></script>) }.map(&.[2]).should eq([vue])
    flagged? { |value| %(<main v-cloak><input value="#{value}"></main>) }.should be_false
  end

  it "reads the braces however they are spelled" do
    flagged? { |value| %(<p ng-app>#{value.gsub("{", "&#123;").gsub("}", "&#125;")}</p>) }.should be_true
    flagged? { |value| %(<p ng-app>#{value.gsub("{{", "{ {")}</p>) }.should be_false
    flagged? { |value| %(<p ng-app>#{value.gsub("{{", "")}</p>) }.should be_false
  end

  it "leaves a value outside the application" do
    flagged? { |value| %(<h1>#{value}</h1><div ng-app="cart"></div>) }.should be_false
    flagged? { |value| %(<div ng-app="cart"><br><p>Cart</p></div><h1>#{value}</h1>) }.should be_false
    flagged? { |value| %(<div id="cart"></div><h1>#{value}</h1><script>new Vue({ el: '#cart' })</script>) }.should be_false
    flagged? { |value| %(<h1>#{value}</h1>) }.should be_false
  end

  it "leaves a value that the framework is told to leave" do
    flagged? { |value| %(<body ng-app><h1 ng-non-bindable>#{value}</h1></body>) }.should be_false
    flagged? { |value| %(<main v-cloak><h1 v-pre>#{value}</h1></main>) }.should be_false
    flagged? { |value| %(<body ng-app><h1>#{value}</h1><script>$interpolateProvider.startSymbol('[[')</script></body>) }.should be_false
    flagged? { |value| %(<div id="app"><h1>#{value}</h1></div><script>new Vue({ el: '#app', delimiters: ['[[', ']]'] })</script>) }.should be_false
  end

  it "leaves delimiters that a script sets" do
    flagged? { |value| %(<div id="app"><h1>#{value}</h1></div><script>const app = Vue.createApp({}); app.config.compilerOptions.delimiters = ['[[', ']]']; app.mount('#app')</script>) }.should be_false
    flagged? { |value| %(<html ng-app><h1>#{value}</h1><p>[[ user.name ]]</p><script src=app.js></script></html>) }.should be_false
    flagged? { |value| %(<html ng-app><h1>#{value}</h1><p>[[ user.name ]] {{ user.id }}</p></html>) }.should be_true
  end

  it "takes no list in a script and no literal for another pair" do
    ["<p>[[Home]]</p>", "<p>[[true]]</p>", "<script>var m=[[a]]</script>", %(<script type="application/json">{"rows":[[a]]}</script>), "<script>x={[{a:1}].map(f)}</script>",
     "<script>var delimiters = [',', ';'];</script>"].each do |other|
      flagged? { |value| %(<html ng-app><h1>#{value}</h1>#{other}</html>) }.should be_true
    end
    flagged? { |value| %(<html ng-app><h1>#{value}</h1><SCRIPT>a</SCRIPT><p>[[ user.name ]]</p></html>) }.should be_false
  end

  it "knows directives without quotes, and those that are a class" do
    ["<p v-if=a>x</p>", "<p v-else>x</p>", %(<p v-once class="a">x</p>)].each do |other|
      flagged? { |value| %(<div id=app><h1>#{value}</h1>#{other}</div>) }.should be_true
    end
    flagged? { |value| %(<div id="shop"><h1>#{value}</h1><p v-if="a">x</p></div><script type="module">import app from './main.js'; app.mount('#shop')</script>) }.should be_true
    flagged? { |value| %(<div class="container ng-cloak"><h1>#{value}</h1></div>) }.should be_true
    flagged? { |value| %(<div class="ng-cloak-x"><h1>#{value}</h1></div><p ng-x>a</p>) }.should be_false
  end

  it "takes no text of an element for its tag" do
    flagged? { |value| %(<textarea placeholder="#{value}">write ng-model here</textarea>) }.should be_false
    flagged? { |value| %(<script data-q="#{value}">x = " ng-app"</script>) }.should be_false
    flagged? { |value| %(<textarea ng-model="q" placeholder="#{value}">x</textarea>) }.should be_true
  end

  it "reads the tag of the value itself, and its link" do
    flagged? { |value| %(<p><input ng-model="q" value="#{value}"></p>) }.should be_true
    flagged? { |value| %(<body ng-app><a href="#{value}">x</a></body>) }.should be_true
    flagged? { |value| %(<body ng-app><input ng-non-bindable value="#{value}"></body>) }.should be_false
  end

  it "takes no class and no prose for a directive" do
    vuetify = ->(value : String) { %(<div class="v-input v-text-field ng-hide-me"><h1>#{value}</h1></div>) }
    flagged?(&vuetify).should be_false
    flagged? { |value| %(<div data-server-rendered="true" id="__nuxt"><div id="app" class="v-app">#{vuetify.call(value)}</div></div>) }.should be_false
    flagged? { |value| %(<div id="app"><h1>#{value}</h1><p>use v-if and v-for here</p></div>) }.should be_false
    flagged? { |value| %(<div id="shop"><h1>#{value}</h1></div><p>men v-neck shirt</p><script>new Swiper({pagination: {el: '#shop'}})</script>) }.should be_false
    flagged? { |value| %(<div id="app" data-server-rendered="true"><h1>#{value}</h1></div><script>new Vue(App).$mount('#app')</script>) }.should be_false
    flagged? { |value| %(<div v-else-if="a"><h1>#{value}</h1></div>) }.should be_true
  end

  # AngularJS compiles the text of its own directives, in an attribute that no other application has.
  it "flags a value in a directive of AngularJS" do
    {"ng-bind-template", "ng-href", "data-ng-src", "ng-srcset", "ng-attr-title", "ng-include"}.each do |name|
      flagged? { |value| %(<body ng-app><a #{name}="/p/#{value}">x</a></body>) }.should be_true, name
    end
  end

  it "leaves Livewire, and the short form in prose or a script" do
    flagged? { |value| %(<div id="app"><h1>#{value}</h1><button wire:click="save" @click="a = 1">x</button></div>) }.should be_false
    flagged? { |value| %(<div id="app"><h1>#{value}</h1></div><p>write &lt;a @click="go"&gt; here, or @click="go"</p>) }.should be_false
    flagged? { |value| %(<div id="app"><h1>#{value}</h1></div><script>var t = '<a @click="go">';</script>) }.should be_false
  end

  it "leaves scripts, comments and Angular 2 and later" do
    flagged? { |value| %(<body ng-app><script>var q = "#{value}"</script></body>) }.should be_false
    flagged? { |value| %(<body ng-app><!-- #{value} --></body>) }.should be_false
    flagged? { |value| %(<app-root ng-version="17.1.0"><h1 _ngcontent-abc>#{value}</h1></app-root>) }.should be_false
  end

  it "leaves an answer that is no page" do
    run(type: "Content-Type: application/json\r\n") { |value| %({"html":"<p ng-app>#{value}</p>"}) }.should be_empty
    run(status: "302 Found") { |value| "<p ng-app>#{value}</p>" }.should be_empty
  end

  it "says what the server evaluates before what the browser does" do
    hits = run { |value| "<p ng-app>#{HTML.unescape(value).gsub(/\{\{(\d)\*(\d)\}\}/) { ($~[1].to_i * $~[2].to_i).to_s }}</p>" }
    hits.map(&.[0]).should eq(["ssti"])
  end

  it "knows the short directives of Vue, and Alpine, which has them too" do
    flagged? { |value| %(<div id="app"><h1>#{value}</h1><product-list :items="items" @select="open"></product-list></div>) }.should be_true
    flagged? { |value| %(<div id="app" x-data="{}"><h1>#{value}</h1><button @click="open = true" :class="a">x</button></div>) }.should be_false
    flagged? { |value| %(<div id="app"><h1>#{value}</h1><p>mail me @home :a=b</p></div>) }.should be_false
    # The word, and not the framework. And behind a long list of classes and a `>`.
    flagged? { |value| %(<div id="app"><h1>#{value}</h1><p>Alpine skiing <a href="/c/alpine-ski">boots</a></p><product-list :items="items"></product-list></div>) }.should be_true
    flagged? { |value| %(<div id="app"><h1>#{value}</h1><product-list class="#{"mt-4 [&>a]:flex " * 50}" :items="items"></product-list></div>) }.should be_true
    flagged? { |value| %(<div id="app"><h1>#{value}</h1><script src="/js/alpine.min.js"></script><product-list :items="items"></product-list></div>) }.should be_false
  end
end
