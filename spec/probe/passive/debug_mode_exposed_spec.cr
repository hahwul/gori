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
end
