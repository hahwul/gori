require "../spec_helper"
require "../support/fake_host"
require "../support/memory_backend"
require "file_utils"

include Gori::Tui

# Two things the Rewriter tab did to a rule the operator was looking at.
#
# `c` (duplicate) built the copy through `Rules#add`, whose `enabled` defaults to true because
# "add a rule" means "start rewriting". Duplicating is not adding: the row the key was pressed
# on says `·` or `✓`, and a copy of a DISABLED rule coming back armed is a live traffic rewrite
# nobody asked for — for a `stub` rule, an endpoint that stops reaching the origin at all.
#
# The PREVIEW pair passed `RuleTarget::Request` unconditionally, so every `RES` rule in the list
# — half of what the tab can express — previewed as "nothing happened", with nothing on screen
# saying the pane could not test it. The side is now read off the sample's own first line.

# The CA is the one slow part of standing a Session up (a root keypair) and no example asserts
# anything about it, so it is built once.
private REWRITER_DUP_CA = File.tempname("gori-rewriter-dup-ca")
Spec.after_suite { FileUtils.rm_rf(REWRITER_DUP_CA) }

private def with_rewriter_controller(&)
  root = File.tempname("gori-rewriter-dup")
  Dir.mkdir_p(root)
  project = Gori::ProjectRegistry.new(root).temp("rewriterdup")
  session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
    Gori::Proxy::Tls::CertAuthority.load_or_create(REWRITER_DUP_CA), Gori::Verbs.registry, project)
  begin
    host = FakeHost.new(session, :rewriter)
    yield RewriterController.new(host), host, session
  ensure
    session.close
    FileUtils.rm_rf(root) if Dir.exists?(root)
  end
end

describe "Gori::Tui::RewriterController#rewriter_duplicate" do
  it "keeps a disabled rule disabled in the copy" do
    with_rewriter_controller do |ctl, host, session|
      rules = session.rules
      rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, "secret", "x",
        name: "redact", enabled: false)
      ctl.selected_rule.try(&.enabled?).should be_false

      host.statuses.clear
      ctl.rewriter_duplicate

      copies = session.rules.rules
      copies.size.should eq(2)
      # The copy is the operator's rule as they were looking at it: same bytes, same state.
      copy = copies.last
      copy.name.should eq("redact copy")
      copy.pattern.should eq("secret")
      copy.enabled?.should be_false
      # And the toast says so, because an off rule is the one case where "duplicated" alone
      # would leave the operator unsure which of the two answers they got.
      host.statuses.first.should eq("rule duplicated (disabled, like the original)")
    end
  end

  it "keeps an enabled rule enabled, and says nothing extra" do
    with_rewriter_controller do |ctl, host, session|
      session.rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, "a", "b")
      host.statuses.clear
      ctl.rewriter_duplicate
      session.rules.rules.map(&.enabled?).should eq([true, true])
      host.statuses.first.should eq("rule duplicated")
    end
  end

  # #1676: a row stored before host globs were judged keeps its `host:port`, and the write path
  # now refuses it, so the toast names that rather than "project busy".
  it "names a stored host the write path refuses, not a busy project" do
    with_rewriter_controller do |ctl, host, session|
      session.store.insert_rule(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
        "a", "b", host: "127.0.0.1:8080").should_not eq(0)
      session.rules.reload
      host.statuses.clear
      ctl.rewriter_duplicate
      session.rules.rules.size.should eq(1)
      host.statuses.first.should contain(":port")
    end
  end
end

describe "Gori::Tui::RewriterController#preview_target" do
  it "reads the side off the sample, so a RESPONSE rule can be previewed at all" do
    with_rewriter_controller do |ctl, _host, session|
      # A response-side rule: before this it could not be tried anywhere in the TUI.
      session.rules.add(Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Head,
        "200 OK", "418 I'm a teapot")
      ctl.preview_target.should eq(Gori::Store::RuleTarget::Request) # the default sample

      ctl.@preview_input.set_text("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\nhi")
      ctl.preview_target.should eq(Gori::Store::RuleTarget::Response)
      ctl.@out.source([] of String)
      ctl.render_body(Screen.new(MemoryBackend.new(100, 40)), Rect.new(0, 0, 100, 40), :body)
      ctl.@out.copy_all.should contain("418 I'm a teapot")
    end
  end

  # The transform is kept between frames, so everything it reads has to be in what it is kept by.
  it "redraws the output when a rule, the sample or a referenced variable changes, and only then" do
    with_rewriter_controller do |ctl, _host, session|
      output = -> do
        ctl.render_body(Screen.new(MemoryBackend.new(100, 40)), Rect.new(0, 0, 100, 40), :body)
        ctl.@out.copy_all
      end
      before = Gori::Settings.project_env_vars
      begin
        ctl.@preview_input.set_text("GET /one HTTP/1.1\r\nHost: a.test\r\n\r\nhi")
        output.call.should contain("/one")
        layout = ctl.@out.@line_at
        output.call
        ctl.@out.@line_at.should eq(layout) # not re-pointed: the pane keeps its wrap memo

        ref = Gori::Env.spell("WHO", Gori::Env::Namespace::Env)
        Gori::Settings.project_env_vars = [{"WHO", "first"}]
        session.rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, "X-Who", ref,
          op: Gori::Store::RuleOp::SetHeader)
        output.call.should contain("X-Who: first")
        Gori::Settings.project_env_vars = [{"WHO", "second"}]
        Gori::Env.bump_highlight_rev
        output.call.should contain("X-Who: second")
        ctl.@preview_input.insert('Z')
        output.call.should contain("ZGET")
        session.rules.toggle(session.rules.rules.first.id)
        output.call.should_not contain("X-Who")
      ensure
        Gori::Settings.project_env_vars = before
        Gori::Env.bump_highlight_rev
      end
    end
  end

  # …and the badge the side goes on has to say the OTHER half of "does this rule fire here".
  # An empty host matches only an UNSCOPED rule, and a response head carries no `Host:` line —
  # so a rule scoped `*.example.com` produces an unchanged pane, which reads exactly like a
  # pattern that missed. The pane names the host it used instead.
  it "names the host it scoped on, and says so when there is none" do
    with_rewriter_controller do |ctl, _host, session|
      session.rules.add(Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Head,
        "200 OK", "418", host: "example.com")
      screen = Screen.new(MemoryBackend.new(100, 40))

      # A response sample: no Host: line anywhere, so the host-scoped rule cannot fire.
      ctl.@preview_input.set_text("HTTP/1.1 200 OK\r\n\r\nhi")
      ctl.render_body(screen, Rect.new(0, 0, 100, 40), :body)
      ctl.preview_host.should eq("")
      ctl.@out.copy_all.should_not contain("418")

      # `host_from_sample` reads a `Host:` line wherever it appears, which is how an operator
      # previews a host-scoped RESPONSE rule at all.
      ctl.@preview_input.set_text("HTTP/1.1 200 OK\r\nHost: api.example.com\r\n\r\nhi")
      ctl.render_body(screen, Rect.new(0, 0, 100, 40), :body)
      ctl.preview_host.should eq("api.example.com")
      ctl.@out.copy_all.should contain("418")
    end
  end

  it "leaves a request sample on the request side" do
    with_rewriter_controller do |ctl, _host, session|
      session.rules.add(Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Head,
        "200 OK", "418 I'm a teapot")
      ctl.preview_target.should eq(Gori::Store::RuleTarget::Request)
      ctl.render_body(Screen.new(MemoryBackend.new(100, 40)), Rect.new(0, 0, 100, 40), :body)
      # A RES rule must not touch a REQ sample — the preview has to mirror the proxy path.
      ctl.@out.copy_all.should_not contain("418")
    end
  end
end
