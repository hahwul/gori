require "../spec_helper"
require "../support/fake_host"
require "../support/memory_backend"
require "file_utils"

# src/gori/tui/probe_group.cr — Probe's Group by rows. By check: a code on 2+ hosts folds into
# one row, a code on one host stays the row it always was. By site: every host folds.

private def row(id : Int64, code : String, host : String, sev = Gori::Store::Severity::Medium, n = 1)
  Gori::Store::ProbeIssueRow.new(id, code, "headers", host, code.upcase, sev,
    Gori::Store::Status::Open, 1_i64, n, nil, nil, 0_i64, 0_i64)
end

private def seed(store, code, host, sev = Gori::Store::Severity::Medium)
  store.upsert_probe_issue(
    Gori::Probe::Detection.new(code, "headers", host, "https://#{host}/", code, sev))
end

# api.test: one High, one Medium, one Low. www.test: the same Medium check.
private def seed_sites(store)
  seed(store, "cors_reflect", "api.test", Gori::Store::Severity::High)
  seed(store, "missing_csp", "www.test")
  seed(store, "missing_csp", "api.test")
  seed(store, "cookie_flags", "api.test", Gori::Store::Severity::Low)
end

# Put the list cursor on the first row the block accepts.
private def cursor_to(view, & : Gori::Tui::ProbeRow -> Bool) : Nil
  view.list_size.times do |i|
    view.select_index(i)
    return if yield view.selected_row.not_nil!
  end
  fail "no such row"
end

private def render_probe(view, width : Int32, height : Int32 = 20) : Array(String)
  b = MemoryBackend.new(width, height)
  view.render(Gori::Tui::Screen.new(b), Gori::Tui::Rect.new(0, 0, width, height))
  (0...height).map { |y| b.row(y) }
end

private PROBE_GROUP_CA = File.tempname("gori-probe-group-ca")
Spec.after_suite { FileUtils.rm_rf(PROBE_GROUP_CA) }

private def with_probe_group_controller(&)
  root = File.tempname("gori-probe-group")
  Dir.mkdir_p(root)
  project = Gori::ProjectRegistry.new(root).temp("probegroup")
  session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
    Gori::Proxy::Tls::CertAuthority.load_or_create(PROBE_GROUP_CA), Gori::Verbs.registry, project)
  begin
    host = FakeHost.new(session, :probe)
    yield Gori::Tui::ProbeController.new(host), host, session.store
  ensure
    session.close
    FileUtils.rm_rf(root) if Dir.exists?(root)
  end
end

describe Gori::Tui::ProbeRow do
  it "folds a code on several hosts at its first member's place, and keeps a lone code plain" do
    findings = [row(1, "hsts", "a", Gori::Store::Severity::High, 3), row(2, "csp", "a"),
                row(3, "hsts", "b", Gori::Store::Severity::Low, 4)]
    rows = Gori::Tui::ProbeRow.build(findings, :check, Set(String).new)
    rows.size.should eq(2)
    rows[0].group?.should be_true
    rows[0].members.not_nil!.map(&.host).should eq(%w[a b])
    rows[0].severity.should eq(Gori::Store::Severity::High)
    rows[0].affected_count.should eq(7)
    rows[1].group?.should be_false
    rows[1].issue.id.should eq(2)

    expanded = Gori::Tui::ProbeRow.build(findings, :check, Set{"hsts"})
    expanded.map { |r| {r.issue.id, r.group?, r.child?} }.should eq(
      [{1_i64, true, false}, {1_i64, false, true}, {3_i64, false, true}, {2_i64, false, false}])
  end

  it "is the flat list, one row per finding, with grouping off" do
    findings = [row(1, "hsts", "a"), row(2, "hsts", "b")]
    rows = Gori::Tui::ProbeRow.build(findings, :off, Set{"hsts"})
    rows.map(&.issue.id).should eq([1, 2])
    rows.none?(&.group?).should be_true
    rows.none?(&.child?).should be_true
  end

  it "folds every site by host, a site with one finding included" do
    findings = [row(1, "hsts", "a", n: 3), row(2, "csp", "b"), row(3, "csp", "a", Gori::Store::Severity::Low)]
    rows = Gori::Tui::ProbeRow.build(findings, :site, Set{"a"})
    rows.map { |r| {r.issue.id, r.group?, r.child?} }.should eq(
      [{1_i64, true, false}, {1_i64, false, true}, {3_i64, false, true}, {2_i64, true, false}])
    rows[0].members.not_nil!.map(&.code).should eq(%w[hsts csp])
  end

  it "orders sites worst first, then by name, and keeps the triage order inside one" do
    high = Gori::Store::Severity::High
    findings = [row(1, "x", "m", high), row(2, "a", "z"), row(3, "b", "c"), row(4, "c", "z"), row(5, "d", "m")]
    Gori::Tui::ProbeRow.order(findings, :site).map(&.id).should eq([1, 5, 3, 2, 4])
    Gori::Tui::ProbeRow.order(findings, :check).map(&.id).should eq([1, 2, 3, 4, 5])
    Gori::Tui::ProbeRow.order(findings, :off).map(&.id).should eq([1, 2, 3, 4, 5])
  end
end

describe "Gori::Tui::ProbeView grouping" do
  it "groups by default, and builds from the filtered rows" do
    with_probe_group_controller do |ctl, _, store|
      seed(store, "missing_csp", "a.test", Gori::Store::Severity::Low) # ranks below the group
      seed(store, "missing_hsts", "a.test")
      seed(store, "missing_hsts", "b.test")
      view = ctl.view
      view.reload(store)
      view.grouping.check?.should be_true
      view.list_size.should eq(2)
      view.row_count.should eq(3) # the drill-in still counts findings
      view.selected_row.not_nil!.group?.should be_true

      b = MemoryBackend.new(100, 20)
      view.render(Gori::Tui::Screen.new(b), Gori::Tui::Rect.new(0, 0, 100, 20))
      b.contains?("2 hosts").should be_true

      # host:a.test leaves one host per code: no group survives the filter.
      view.start_query
      "host:a.test".each_char { |c| view.query_insert(c) }
      view.list_size.should eq(2)
      view.row_count.should eq(2)
      view.selected_row.not_nil!.group?.should be_false
    end
  end

  it "expands on ↵, collapses on ← from the group or a host, and opens a host's detail" do
    with_probe_group_controller do |ctl, _, store|
      seed(store, "missing_hsts", "a.test")
      seed(store, "missing_hsts", "b.test")
      view = ctl.view
      view.reload(store)
      ctl.probe_open # ↵ on the group: expand, no detail
      view.detail_open?.should be_false
      view.list_size.should eq(3)
      ctl.probe_open # already open: nothing moves (a second click stays on its row)
      view.selected_row.not_nil!.group?.should be_true
      ctl.probe_move(1)
      view.selected_row.not_nil!.child?.should be_true
      ctl.probe_move(1)
      host = view.selected_issue.not_nil!.host
      ctl.probe_collapse
      view.list_size.should eq(1)
      view.selected_row.not_nil!.group?.should be_true

      ctl.probe_open
      ctl.probe_move(2)
      ctl.probe_open
      view.detail_open?.should be_true
      view.detail_issue.not_nil!.host.should eq(host)
      # The rail and step walk findings: 2/2, and a step back opens the other host.
      view.detail_crumb.not_nil!.pos.should eq("2/2")
      ctl.probe_step_item(-1)
      view.detail_crumb.not_nil!.pos.should eq("1/2")
    end
  end

  it "keeps a group expanded across a live reload, by code" do
    with_probe_group_controller do |ctl, _, store|
      seed(store, "missing_hsts", "a.test")
      seed(store, "missing_hsts", "b.test")
      view = ctl.view
      view.reload(store)
      view.expand_selected
      seed(store, "missing_hsts", "c.test")
      view.reload(store)
      view.expanded?("missing_hsts").should be_true
      view.list_size.should eq(4)
      view.selected_row.not_nil!.group?.should be_true
    end
  end

  it "restores today's flat list exactly when toggled off" do
    with_probe_group_controller do |ctl, host, store|
      seed(store, "missing_hsts", "a.test")
      seed(store, "missing_hsts", "b.test")
      seed(store, "missing_csp", "a.test")
      view = ctl.view
      view.reload(store)
      ctl.probe_toggle_group
      host.statuses.last.should eq("grouping findings by site")
      ctl.probe_toggle_group
      view.grouping.off?.should be_true
      host.statuses.last.should eq("one row per finding")
      ids = (0...view.list_size).map { |i| view.select_index(i); view.selected_issue.not_nil!.id }
      ids.should eq(store.probe_issue_rows.map(&.id))
    end
  end

  it "dismisses a group row through Dismiss all with this code" do
    with_probe_group_controller do |ctl, host, store|
      seed(store, "missing_hsts", "a.test")
      seed(store, "missing_hsts", "b.test")
      seed(store, "missing_csp", "c.test", Gori::Store::Severity::Low)
      ctl.view.reload(store)
      ctl.probe_dismiss
      host.confirms.last[0].should eq("DISMISS GROUP")
      store.probe_issue_rows.select(&.code.==("missing_hsts")).all?(&.status.false_positive?).should be_true
      store.probe_issue_rows.find!(&.code.==("missing_csp")).status.open?.should be_true
    end
  end

  # `dismiss_open_by_code` ignores the query and the closed lens: it muted hosts the row did
  # not show, and could not re-open a dismissed group.
  it "dismisses only the hosts the group row shows, and re-opens a fully dismissed group" do
    with_probe_group_controller do |ctl, host, store|
      %w[a.test b.test c.test].each { |h| seed(store, "missing_hsts", h) }
      view = ctl.view
      view.reload(store)
      view.start_query
      "-host:c.test".each_char { |c| view.query_insert(c) }
      view.stop_query
      view.selected_row.not_nil!.members.not_nil!.size.should eq(2)
      ctl.probe_dismiss
      host.confirms.last.should eq({"DISMISS GROUP", "Dismiss 2 findings of “missing_hsts”?"})
      by_host = store.probe_issue_rows.to_h { |r| {r.host, r.status} }
      by_host["c.test"].open?.should be_true
      by_host["a.test"].false_positive?.should be_true

      view.toggle_show_closed
      ctl.probe_dismiss
      host.confirms.last.should eq({"DISMISS GROUP", "Re-open 2 findings of “missing_hsts”?"})
      store.probe_issue_rows.all?(&.status.open?).should be_true
    end
  end

  it "stays on the next host after dismissing one from an expanded group" do
    with_probe_group_controller do |ctl, _, store|
      %w[a.test b.test c.test].each { |h| seed(store, "missing_hsts", h) }
      view = ctl.view
      view.reload(store)
      ctl.probe_open
      ctl.probe_move(1)
      first = view.selected_issue.not_nil!.host
      ctl.probe_dismiss
      view.reload(store)
      row = view.selected_row.not_nil!
      row.child?.should be_true
      row.issue.host.should_not eq(first)
    end
  end

  it "refuses the single-finding actions on a group row" do
    with_probe_group_controller do |ctl, host, store|
      seed(store, "missing_hsts", "a.test")
      seed(store, "missing_hsts", "b.test")
      ctl.view.reload(store)
      ctl.probe_delete
      ctl.probe_dismiss_host
      host.confirms.should be_empty
      host.statuses.should eq(["expand the group and pick a host"] * 2)
      ctl.refuse_group?.should be_true
      store.probe_issue_rows.size.should eq(2)
      ctl.probe_issue_selected?.should be_true # copy still answers: every host's line
    end
  end
end

describe "Gori::Tui::ProbeView grouped by site" do
  it "draws each site with its tallies, and its findings beneath when expanded" do
    with_probe_group_controller do |ctl, _, store|
      seed_sites(store)
      view = ctl.view
      view.grouping = :site
      view.reload(store)
      view.list_size.should eq(2)
      view.row_count.should eq(4)
      lines = render_probe(view, 100)
      lines.find!(&.includes?("▸ api.test")).should match(/HIGH +▸ api\.test +H:1 M:1 L:1 +3 findings/)
      # The tallies end in one column whatever the count beside them.
      lines.compact_map(&.match(/▸.*:1(?= )/).try(&.end)).uniq!.size.should eq(1)
      lines.find!(&.includes?("▸ www.test")).should match(/MED +▸ www\.test +M:1 +1 finding\b/)

      ctl.probe_open
      view.list_size.should eq(5)
      lines = render_probe(view, 100)
      lines.find!(&.includes?("▾ api.test")).should contain("3 findings")
      # The child names its check and category; the site is said once, above it.
      lines.find!(&.includes?("· cors_reflect")).should match(/HIGH +header +· cors_reflect/)
      lines.count(&.includes?("api.test")).should eq(1)
      ctl.probe_move(1)
      view.selected_issue.not_nil!.code.should eq("cors_reflect")
      ctl.probe_collapse
      view.site_selected?.should be_true
      view.list_size.should eq(2)
    end
  end

  # The host is the row's name: the total goes first, then the tallies, and never the host.
  it "gives up its counts before the host name on a narrow list" do
    with_probe_group_controller do |ctl, _, store|
      seed_sites(store)
      ctl.view.grouping = :site
      ctl.view.reload(store)
      row = render_probe(ctl.view, 42).find!(&.includes?("api.test"))
      row.should contain("H:1 M:1 L:1")
      row.should_not contain("finding")
      row = render_probe(ctl.view, 30).find!(&.includes?("api.test"))
      row.should_not contain("H:1")
    end
  end

  it "previews a site's findings and the technologies seen on it" do
    with_probe_group_controller do |ctl, _, store|
      seed_sites(store)
      store.upsert_probe_issue(Gori::Probe::Detection.new("tech_server", "tech", "www.test",
        "https://www.test/", "Server", Gori::Store::Severity::Info, "nginx/1.2"))
      ctl.view.grouping = :site
      ctl.view.reload(store)
      ctl.probe_move(1)
      ctl.view.selected_row.not_nil!.issue.host.should eq("www.test")
      prev = Gori::Settings.probe_preview
      Gori::Settings.probe_preview = true
      begin
        text = render_probe(ctl.view, 100, 40).join('\n')
        text.should contain("FINDINGS (2) · → expands")
        text.should contain("2 findings  ·  M:1 I:1")
        text.should match(/tech  nginx/)
      ensure
        Gori::Settings.probe_preview = prev
      end
    end
  end

  it "keeps the cursor on the same finding's group round the cycle, and the open folds apart" do
    with_probe_group_controller do |ctl, _, store|
      seed_sites(store)
      view = ctl.view
      view.reload(store)
      cursor_to(view, &.group?)
      ctl.probe_open # the missing_csp check, on both sites
      view.expanded?("missing_csp").should be_true
      ctl.probe_toggle_group
      view.site_selected?.should be_true
      view.expanded?("missing_csp").should be_false
      2.times { ctl.probe_toggle_group }
      view.grouping.check?.should be_true
      view.expanded?("missing_csp").should be_true
    end
  end

  it "steps the drill-in through one site before the next" do
    with_probe_group_controller do |ctl, _, store|
      seed_sites(store)
      view = ctl.view
      view.grouping = :site
      view.reload(store)
      ctl.probe_open
      ctl.probe_move(1)
      ctl.probe_open
      hosts = [view.detail_issue.not_nil!.host]
      3.times { ctl.probe_step_item(1); hosts << view.detail_issue.not_nil!.host }
      hosts.should eq(%w[api.test api.test api.test www.test])
      ctl.probe_close
      view.site_selected?.should be_true # www.test is folded: the cursor is on its row
    end
  end

  it "dismisses the findings a site row shows, and re-opens only the dismissed ones" do
    with_probe_group_controller do |ctl, host, store|
      seed_sites(store)
      view = ctl.view
      view.grouping = :site
      view.reload(store)
      view.start_query
      "-code:cookie".each_char { |c| view.query_insert(c) }
      view.stop_query
      ctl.probe_dismiss
      host.confirms.last.should eq({"DISMISS GROUP", "Dismiss 2 findings on api.test?"})
      host.statuses.last.should eq("dismissed 2 findings on api.test")
      status = ->(code : String, h : String) { store.probe_issue_rows.find! { |r| r.code == code && r.host == h }.status }
      status.call("cookie_flags", "api.test").open?.should be_true # hidden by the query
      status.call("missing_csp", "www.test").open?.should be_true  # another site

      # A promoted finding on the same site is not re-opened with the dismissed ones.
      promoted = store.probe_issue_rows.find!(&.code.==("cookie_flags")).id
      store.update_probe_issue_status(promoted, Gori::Store::Status::Confirmed)
      view.cancel_query
      view.toggle_show_closed
      view.reload(store)
      cursor_to(view, &.issue.host.==("api.test"))
      ctl.probe_dismiss
      host.confirms.last.should eq({"DISMISS GROUP", "Re-open 2 findings on api.test?"})
      status.call("cookie_flags", "api.test").confirmed?.should be_true
      status.call("cors_reflect", "api.test").open?.should be_true
    end
  end

  # The first member's code would have been dismissed on every other site as well.
  it "refuses a code dismiss on a site row, and takes the host one" do
    with_probe_group_controller do |ctl, host, store|
      seed_sites(store)
      ctl.view.grouping = :site
      ctl.view.reload(store)
      ctl.probe_dismiss_code
      ctl.probe_delete
      host.confirms.should be_empty
      host.statuses.should eq(["expand the site and pick a finding"] * 2)
      ctl.probe_dismiss_host
      host.confirms.last.should eq({"DISMISS GROUP", "Dismiss all open findings on api.test?"})
      store.probe_issue_rows.select(&.status.open?).map(&.host).should eq(%w[www.test])
    end
  end

  # Losing its worst finding ranks a site lower, so the group's rows move under the cursor.
  it "stays among a site's findings when dismissing its worst one moves the site" do
    with_probe_group_controller do |ctl, _, store|
      seed(store, "cors_reflect", "a.test", Gori::Store::Severity::High)
      seed(store, "missing_csp", "a.test")
      seed(store, "missing_hsts", "a.test")
      seed(store, "cors_reflect", "b.test", Gori::Store::Severity::High)
      view = ctl.view
      view.grouping = :site
      view.reload(store)
      ctl.probe_open
      ctl.probe_move(1)
      view.selected_issue.not_nil!.severity.high?.should be_true
      2.times do
        ctl.probe_dismiss
        row = view.selected_row.not_nil!
        row.child?.should be_true
        row.issue.host.should eq("a.test")
      end
      view.list_size.should eq(3) # b.test, a.test and its last finding
    end
  end

  it "folds a host seen in two letter cases into one site, and names an empty one" do
    with_probe_group_controller do |ctl, host, store|
      seed(store, "missing_csp", "API.test")
      seed(store, "missing_hsts", "api.test")
      seed(store, "missing_csp", "", Gori::Store::Severity::Low)
      view = ctl.view
      view.grouping = :site
      view.reload(store)
      view.list_size.should eq(2)
      view.selected_row.not_nil!.members.not_nil!.size.should eq(2)
      ctl.probe_move(1)
      ctl.probe_dismiss
      host.confirms.last[1].should eq("Dismiss 1 finding on (no host)?")
    end
  end
end
