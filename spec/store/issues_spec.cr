require "../spec_helper"

# `Store#insert_issue` and the ONE invariant every surface that answers "what backs this
# issue" now depends on: an issue filed FROM a flow carries an `entity_links` row for that
# flow, written in the same transaction as the issue itself.
#
# The primary flow is the first RELATED row — in the TUI card, the Markdown report, the JSON
# export and MCP — so a `flow_id` with no link row is an issue whose own seed is missing from
# the list. `Links.issue_links` synthesises the row for the projects and hand-edits that can
# still produce one (spec/store/entity_links_spec.cr pins that half); nothing this store
# WRITES may need it, which is what this file pins.

private def flow(store, target = "/x") : Int64
  store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: "acme.test", port: 443, method: "GET",
    target: target, http_version: "HTTP/1.1",
    head: "GET #{target} HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice,
    source: Gori::FlowSource::Kind::Proxy))
end

private def issue_links(store, id : Int64) : Array(Gori::Store::EntityLink)
  store.list_links(Gori::Store::LinkOwnerKind::Issue, id)
end

describe "Store#each_issue_with_relations" do
  it "reads a chunk before yielding and sees edits on the next read" do
    with_store do |store|
      first = store.insert_issue("first", Gori::Store::Severity::Low, nil, nil)
      second = store.insert_issue("second", Gori::Store::Severity::Low, nil, nil)
      rows = [first, second].map { |id| store.get_issue(id).not_nil! }
      seen = [] of Int64
      store.each_issue_with_relations(rows) do |issue, related|
        if issue.id == first
          store.add_link(Gori::Store::LinkOwnerKind::Issue, second, Gori::Store::LinkRefKind::Flow, 12_i64).should_not be_nil
        end
        related.links.should be_empty
        seen << issue.id
      end
      seen.should eq([first, second])
      store.each_issue_with_relations(rows) do |issue, related|
        related.links.should eq(issue_links(store, issue.id))
      end
      issue_links(store, second).size.should eq(1)
    end
  end
end

describe "Store#issues_page" do
  it "keeps the list order, exact notes and matched total across an ID chunk" do
    with_store do |store|
      store.issues_page(0, 10).should eq({[] of Gori::Store::Issue, 0})
      size = Gori::Store::ID_CHUNK + 3
      store.@db.exec(<<-SQL, size * 2)
        WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x < ?)
        INSERT INTO issues(created_at,updated_at,title,severity,host,notes)
        SELECT x/10, x, 'Meeting ' || x, x%5, CASE WHEN x%2=0 THEN 'day.test' END,
               'notes' || char(0) || x FROM n
        SQL
      all = store.issues
      store.issues_page(3, 11).should eq({all[3, 11], all.size})
      expected = all.select { |issue| issue.host == "day.test" }
      store.issues { |row| row.host == "day.test" }.should eq(expected)
      store.issue_rows { |row| row.host == "day.test" }.map(&.id).should eq(expected.map(&.id))
      store.count_issues { |row| row.host == "day.test" }.should eq(size)
      store.issues { false }.should be_empty
      store.issues { true }.should eq(all)
      page, total = store.issues_page(1, size - 2) { |row| row.host == "day.test" }
      page.should eq(expected[1, size - 2])
      total.should eq(size)
      page.last.notes.should eq("notes\0#{page.last.id}")
      store.issues_page(Int32::MAX, 10) { |row| !row.host.nil? }.should eq({[] of Gori::Store::Issue, size})
      store.issues_page(Int32::MAX, 10).should eq({[] of Gori::Store::Issue, all.size})
    end
  end
end

describe "Store#insert_issue" do
  it "round-trips embedded NUL bytes in an issue notes body" do
    with_store do |store|
      body = String.new(Bytes[0x62, 0x65, 0x66, 0x6f, 0x72, 0x65, 0x00, 0x61, 0x66, 0x74, 0x65, 0x72])
      id = store.insert_issue("NUL notes", Gori::Store::Severity::Low, nil, nil, notes: body)

      store.get_issue(id).not_nil!.notes.to_slice.should eq(body.to_slice)
      store.issues.find! { |row| row.id == id }.notes.to_slice.should eq(body.to_slice)
    end
  end

  it "lists rows as `issues` does, apart from the notes" do
    with_store do |store|
      [Gori::Store::Severity::Low, Gori::Store::Severity::Critical, Gori::Store::Severity::Low].each_with_index do |sev, i|
        store.insert_issue("issue #{i}", sev, i == 1 ? nil : "h#{i}.test", nil, i == 0 ? "7.5" : nil, notes: "body #{i}")
      end
      store.update_issue(store.issues.first.id, status: Gori::Store::Status::Confirmed)
      shape = ->(f : Gori::Store::IssueBase) do
        {f.id, f.created_at, f.updated_at, f.title, f.severity, f.host, f.flow_id, f.status, f.cvss, f.cvss_score}
      end
      store.issue_rows.map { |f| shape.call(f) }.should eq(store.issues.map { |f| shape.call(f) })
      store.issue_rows.size.should eq(3)
    end
  end

  it "links the primary flow in the same write" do
    with_store do |store|
      fid = flow(store)
      id = store.insert_issue("SQLi", Gori::Store::Severity::High, "acme.test", fid)
      id.should_not eq(0)
      links = issue_links(store, id)
      links.size.should eq(1)
      links[0].ref_kind.flow?.should be_true
      links[0].ref_id.should eq(fid)
      links[0].owner_id.should eq(id)
    end
  end

  it "normalises empty and whitespace-only hosts to nil on insert and update" do
    with_store do |store|
      id1 = store.insert_issue("Empty host", Gori::Store::Severity::Low, "", nil)
      store.get_issue(id1).not_nil!.host.should be_nil

      id2 = store.insert_issue("Spaces host", Gori::Store::Severity::Low, "   ", nil)
      store.get_issue(id2).not_nil!.host.should be_nil

      id3 = store.insert_issue("Trim host", Gori::Store::Severity::Low, "  acme.test  ", nil)
      store.get_issue(id3).not_nil!.host.should eq("acme.test")

      store.update_issue(id3, host: "   ")
      store.get_issue(id3).not_nil!.host.should be_nil
    end
  end

  # Every headless filer routes through this one method — `gori run issues create --flow`,
  # MCP `create_issue(flow_id:)`, the Probe analyzer's automatic filing, the TUI form — so
  # the guarantee holds for all of them without each having to remember the link.
  it "holds for a second issue on the same flow, and returns the ISSUE's id both times" do
    with_store do |store|
      fid = flow(store)
      a = store.insert_issue("first", Gori::Store::Severity::Low, "acme.test", fid)
      b = store.insert_issue("second", Gori::Store::Severity::Low, "acme.test", fid)
      b.should eq(a + 1)
      store.get_issue(a).not_nil!.title.should eq("first")
      store.get_issue(b).not_nil!.title.should eq("second")
      issue_links(store, a).map(&.ref_id).should eq([fid])
      issue_links(store, b).map(&.ref_id).should eq([fid])
    end
  end

  it "writes no link for a standalone issue" do
    with_store do |store|
      id = store.insert_issue("hand-written", Gori::Store::Severity::Info, nil, nil)
      issue_links(store, id).should be_empty
      store.get_issue(id).not_nil!.flow_id.should be_nil
    end
  end

  # The link is the seed, not a claim the flow exists: a caller that passes an id for a flow
  # the store never had (or one already pruned) still gets its issue, and `Links.resolve` is
  # what says `(gone)`. The CLI and MCP refuse such an id at their own boundary.
  it "still files the issue when the flow id names nothing" do
    with_store do |store|
      id = store.insert_issue("imported", Gori::Store::Severity::Low, "acme.test", 4242_i64)
      id.should_not eq(0)
      links = issue_links(store, id)
      links.size.should eq(1)
      Gori::Links.resolve(store, links[0]).stale?.should be_true
    end
  end

  # Every source file that writes an issue goes through `insert_issue` — there is no second
  # INSERT that could skip the link. A new one would have to be added here deliberately.
  it "is the only INSERT INTO issues in the source tree" do
    writers = [] of String
    glob_files(__DIR__, "..", "..", "src", "**", "*.cr").each do |path|
      writers << path if File.read(path).includes?("INSERT INTO issues")
    end
    writers.map { |p| File.basename(p) }.should eq(["issues.cr"])
  end
end

describe "Store#save_issue_notes" do
  it "compares the complete stored value, including bytes after a NUL" do
    with_store do |store|
      original = "line\0original"
      peer = "line\0peer"
      newer_peer = "line\0newer peer"
      id = store.insert_issue("writeup", Gori::Store::Severity::Low, nil, nil, notes: original)
      expected = store.get_issue(id).not_nil!.notes
      store.update_issue(id, notes: peer).should be_true

      refused = store.save_issue_notes(id, "mine", expected: expected)
      refused.status.conflict?.should be_true
      refused.current.should eq(peer)
      store.update_issue(id, notes: newer_peer).should be_true

      refused_again = store.save_issue_notes(id, "mine", expected: expected, overwrite: refused.current)
      refused_again.status.conflict?.should be_true
      refused_again.current.should eq(newer_peer)
      store.get_issue(id).not_nil!.notes.should eq(newer_peer)

      store.save_issue_notes(id, "mine", expected: expected, overwrite: refused_again.current)
        .status.committed?.should be_true
      store.get_issue(id).not_nil!.notes.should eq("mine")
    end
  end

  it "reports a deleted issue even when an overwrite was confirmed" do
    with_store do |store|
      id = store.insert_issue("writeup", Gori::Store::Severity::Low, nil, nil, notes: "original")
      store.update_issue(id, notes: "peer").should be_true
      refused = store.save_issue_notes(id, "mine", expected: "original")
      store.delete_issue(id).should be_true

      store.save_issue_notes(id, "mine", expected: "original", overwrite: refused.current)
        .status.missing?.should be_true
      store.get_issue(id).should be_nil
    end
  end
end

# An issue's host and seed flow can be rewritten after create (#1686). A new seed gets its
# link row as `insert_issue` writes one; the old seed stays as an ordinary link.
describe "Store#update_issue host and flow" do
  it "sets and clears the host and the seed flow, keeping the old seed linked" do
    with_store do |store|
      a, b = flow(store, "/a"), flow(store, "/b")
      id = store.insert_issue("x", Gori::Store::Severity::Low, "ex ample", a)

      store.update_issue(id, host: "good", flow_id: b).should be_true
      issue = store.get_issue(id).not_nil!
      issue.host.should eq("good")
      issue.flow_id.should eq(b)
      issue_links(store, id).map(&.ref_id).sort!.should eq([a, b].sort!)

      store.update_issue(id, clear_host: true, clear_flow: true).should be_true
      issue = store.get_issue(id).not_nil!
      issue.host.should be_nil
      issue.flow_id.should be_nil
    end
  end
end

# A seed with no link row of its own (a pre-migration or imported issue, a link deleted by
# SQL) is synthesised by `Links.issue_links`; a reseed must not make it vanish (#1686).
describe "Store#update_issue on a seed with no link row" do
  it "keeps the old seed as evidence when the seed changes or is cleared" do
    with_store do |store|
      a, b = flow(store, "/a"), flow(store, "/b")
      changed = store.insert_issue("x", Gori::Store::Severity::Low, nil, a)
      cleared = store.insert_issue("y", Gori::Store::Severity::Low, nil, a)
      [changed, cleared].each do |id|
        store.remove_link(Gori::Store::LinkOwnerKind::Issue, id, Gori::Store::LinkRefKind::Flow, a).should be_true
      end

      store.update_issue(changed, flow_id: b).should be_true
      store.update_issue(cleared, clear_flow: true).should be_true
      issue_links(store, changed).map(&.ref_id).sort!.should eq([a, b].sort!)
      issue_links(store, cleared).map(&.ref_id).should eq([a])
    end
  end
end
