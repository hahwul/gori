require "../../spec_helper"
require "../../support/probe_harness"

private def debug_pages(store, body : String) : Array(String?)
  probe_analyze_html(store, body).select(&.code.==("debug_mode_exposed")).map(&.evidence)
end

describe Gori::Probe::Passive::DebugModeExposed do
  it "flags the debug pages and toolbars by what they print themselves" do
    with_store do |store|
      {
        "<h1>An unhandled exception occurred while processing the request.</h1>"                                                      => "ASP.NET Core developer exception page",
        "<h2>No route matches [GET] /x</h2><p><code>Rails.root: /srv/app</code></p>"                                                  => "Rails development error page",
        "<link rel='stylesheet' href='/_debugbar/assets/stylesheets?v=1'>"                                                            => "Laravel Debugbar",
        "<script>var phpdebugbar = new PhpDebugBar.DebugBar();</script>"                                                              => "Laravel Debugbar",
        %(<div id="djDebug" class="djdt-hidden" dir="ltr">)                                                                           => "Django Debug Toolbar",
        %(<div id="yii-debug-toolbar" data-url="/debug">)                                                                             => "Yii debug toolbar",
        "<H1>Server Error in '/' Application.<hr></H1><h2><i>Compilation Error</i></h2><b> Source File: </b>c:\\web\\Default.aspx.cs" => "ASP.NET detailed error page",
      }.each do |body, label|
        debug_pages(store, body).should eq([label])
      end
    end
  end

  it "flags the toolbars of CodeIgniter, CakePHP and Flask, and Next.js's App Router in development" do
    with_store do |store|
      {
        %(<script id="debugbar_loader" data-time="1.2" src="https://app.test/index.php?debugbar"></script>)                    => "CodeIgniter debug toolbar",
        %(<script id="__debug_kit_script" data-id="1" src="/debug_kit/js/inject-iframe.js"></script>)                          => "CakePHP DebugKit",
        %(<div id="flDebug" style="display:none;">)                                                                            => "Flask debug toolbar",
        %q(<script>self.__next_f.push([1,"0:{\"P\":null,\"b\":\"development\",\"p\":\"\"}"])</script>)                         => "Next.js development server",
        %q(<script>self.__next_f.push([1,"1:\"$S\"\n0:{\"P\":null,\"c\":[\"\"],\"S\":false,\"b\":\"development\"}"])</script>) => "Next.js development server",
        %(<script src="/_next/static/development/_buildManifest.js"></script>)                                                 => "Next.js development server",
      }.each { |body, label| debug_pages(store, body).should eq([label]) }
      [%q(<script>self.__next_f.push([1,"0:{\"b\":\"k2Jx9\",\"stage\":\"development\"}"])</script>),
       %q(<script>self.__next_f.push([1,"0:{\"P\":null,\"c\":[\"\"],\"S\":false,\"b\":\"k2Jx9\"}"])</script>),
       %q(<script>self.__next_f.push([1,"3:{\"a\":\"stage\",\"b\":\"development\"}"])</script>),
       %q(<script>self.__next_f.push([1,"5:{\"c\":\"planning\",\"b\":\"development\"}"])</script>),
       %q(<script>self.__next_f.push([1,"3:{\"user\":{\"b\":\"development\"}}"])</script>),
       "<code>GET /_next/static/development/_buildManifest.js 404</code>", %(<p>Our "development" plan</p>), %(<div id="debugbar_loader">)]
        .each { |body| debug_pages(store, body).should be_empty, body }
    end
  end

  it "flags the record that Clockwork and Yii name in a header" do
    with_store do |store|
      found = ->(headers : String) do
        probe_check(Gori::Probe::Passive::DebugModeExposed.new, probe_capture_flow(store, "HTTP/1.1 200 OK\r\n#{headers}\r\n")).map(&.evidence)
      end
      found.call("X-Clockwork-Id: 1735529700-1234-567\r\n").should eq(["Clockwork (X-Clockwork-Id header)"])
      found.call("X-Debug-Tag: 6771\r\nX-Debug-Link: /debug/default/view?tag=6771\r\n").should eq(["Yii debugger (X-Debug-Tag header)"])
      found.call("X-Debug-Tag: 6771\r\n").should be_empty
    end
  end

  it "does not flag a page that names or quotes them" do
    with_store do |store|
      ["<p>An unhandled exception occurred while processing the request. What now?</p>",
       "<p>Set Rails.root and install PhpDebugBar or the Django Debug Toolbar (#djDebug).</p>",
       "<code>&lt;div id=\"djDebug\"&gt;</code>",
       "<H1>Server Error in '/' Application.<hr></H1> Source File: Not Available. The current custom error settings for this application prevent the details of the application error from being viewed remotely"].each do |body|
        debug_pages(store, body).should be_empty, body
      end
    end
  end

  it "does not flag a post that quotes a toolbar's script or the ASP.NET page" do
    with_store do |store|
      ["<pre>var phpdebugbar = new PhpDebugBar.DebugBar();</pre>",
       "<pre>Server Error in '/' Application. Source Error: Line 1</pre>"].each do |body|
        debug_pages(store, body).should be_empty, body
      end
    end
  end

  it "flags the exception pages of Rack, Sinatra and Symfony" do
    with_store do |store|
      {
        "<p>You're seeing this error because you use <code>Rack::ShowExceptions</code>.</p>"           => "Rack/Sinatra debug page (show_exceptions)",
        "You're seeing this error because you have\nenabled the <code>show_exceptions</code> setting." => "Rack/Sinatra debug page (show_exceptions)",
        %(<div class="exception-summary "><div class="container">)                                     => "Symfony exception page (APP_DEBUG)",
        %(<div class="trace trace-as-html" id="trace-box-1">)                                          => "Symfony exception page (APP_DEBUG)",
      }.each { |body, label| debug_pages(store, body).should eq([label]) }
      debug_pages(store, "<p>Why am I seeing this error because you use &lt;code&gt;Rack::ShowExceptions?</p>").should be_empty
    end
  end

  it "finds a toolbar at the end of a long page" do
    with_store do |store|
      page = "<p>#{"lorem ipsum " * 8}</p>" * 1500
      debug_pages(store, %(<html>#{page}<div id="djDebug" class="djdt-hidden"></body>)).should eq(["Django Debug Toolbar"])
      debug_pages(store, %(<html>#{page}<script src="/_debugbar/assets/javascript?v=1"></script></body>)).should eq(["Laravel Debugbar"])
    end
  end

  # An upgrade guide names the package, an answer the class.
  it "takes Ignition's and Whoops's names for their page only on an error" do
    with_store do |store|
      {"composer require spatie/laravel-ignition" => "Laravel Ignition debug page", "at Whoops\\Run->handleError()" => "PHP Whoops error page"}.each do |text, label|
        found = ->(status : Int32) do
          probe_analyze(store, resp_head: "HTTP/1.1 #{status} X\r\nContent-Type: text/html\r\n\r\n", status: status, body: "<p>#{text}</p>")
            .select(&.code.==("debug_mode_exposed")).map(&.evidence)
        end
        found.call(500).should eq([label])
        found.call(200).should be_empty
      end
    end
  end

  it "flags IIS's detailed errors and a development server in front of visitors" do
    with_store do |store|
      {
        %(<script type="module" src="/@vite/client"></script>)                                              => "Vite development server",
        %(<script type="module" src="https://app.test/base/@vite/client"></script>)                         => "Vite development server",
        %(<script id="__NEXT_DATA__" type="application/json">{"props":{},"buildId":"development"}</script>) => "Next.js development server",
      }.each { |body, label| debug_pages(store, body).should eq([label]) }
      {"<title>404 - File or directory not found.</title>", "<p>Load <code>/@vite/client</code> first</p>",
       %({"buildId":"8f3k2"})}.each { |body| debug_pages(store, body).should be_empty }
    end
  end

  it "tells Django's own page from a guide that names the setting" do
    with_store do |store|
      setting = "You are seeing this error because you have <code>DEBUG = True</code> in\n your Django settings"
      debug_pages(store, "<p>#{setting} file. Change that to <code>False</code>, and Django will display a standard page.</p>").should eq(["Django debug page (DEBUG=True)"])
      debug_pages(store, "<p>#{setting} file.\n Change that to <code>False</code>, and Django will display a standard page.</p>").size.should eq(1)
      debug_pages(store, "<p>#{setting}, so errors show a traceback.</p>").should be_empty
    end
  end

  it "reads the detailed error of IIS in the server's language, and only in an error" do
    with_store do |store|
      found = ->(title : String, status : Int32) { probe_analyze(store, resp_head: "HTTP/1.1 #{status} X\r\nContent-Type: text/html\r\n\r\n", status: status, body: "<html><head><title>#{title}</title></head></html>").select(&.code.==("debug_mode_exposed")).map(&.evidence) }
      {"IIS 10.0 Detailed Error - 404.0 - Not Found", "IIS 10.0 자세한 오류 - 404.0 - Not Found", "Detaillierter IIS 10.0-Fehler - 500.19 - Internal Server Error"}.each do |title|
        found.call(title, 404).should eq(["IIS detailed error page"]), title
      end
      found.call("IIS 10.0 Detailed Error - 500.19 - Internal Server Error | Stack", 200).should be_empty
      found.call("404 - File or directory not found.", 404).should be_empty
    end
  end
end
