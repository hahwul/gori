require "../spec_helper"

# The `affected` rule every upsert applies: parse the stored list (unparseable ⇒ empty), add the
# URL unless it is there or the list is at the cap, serialize. The writer keeps a memo of the list,
# which may only change how often that runs.
private def reference_affected(stored : String, url : String) : String
  urls = begin
    Array(String).from_json(stored)
  rescue
    [] of String
  end
  urls << url if !urls.includes?(url) && urls.size < Gori::Store::PROBE_AFFECTED_CAP
  urls.to_json
end

private def detection(url : String, sev = Gori::Store::Severity::Low, code = "hsts_missing",
                      host = "a.test") : Gori::Probe::Detection
  Gori::Probe::Detection.new(code, "headers", host, url, "Title #{sev}", sev, "ev", 1_i64)
end

private def raw_row(store : Gori::Store, code = "hsts_missing", host = "a.test") : {String, Int64, Int32, String}
  store.@db.query_one("SELECT affected, hit_count, severity, title FROM probe_issues WHERE code = ? AND host = ?",
    code, host, as: {String, Int64, Int32, String})
end

describe "Store#upsert_probe_issues — the affected list" do
  it "holds exactly what the parse/add/serialize rule writes: new URL, present URL, at the cap" do
    with_store do |store|
      store.upsert_probe_issue(detection("https://a.test/0")) # the INSERT writes [url]
      model = ["https://a.test/0"].to_json
      raw_row(store)[0].should eq(model)

      urls = [] of String
      # new URLs up to and past the cap, with repeats of present ones interleaved, and URLs
      # whose JSON form escapes (quote, backslash, control char, non-ASCII, a `/`).
      70.times do |i|
        urls << "https://a.test/#{i}"
        urls << "https://a.test/#{i // 2}"                            # present (or new, early on)
        urls << %(https://a.test/q?x="#{i}"\\y\u0001/é) if i % 9 == 0 # escapes
      end
      hits = 1_i64
      urls.each do |url|
        store.upsert_probe_issue(detection(url))
        hits += 1
        model = reference_affected(model, url)
        row = raw_row(store)
        row[0].should eq(model)
        row[1].should eq(hits)
      end
      Array(String).from_json(model).size.should eq(Gori::Store::PROBE_AFFECTED_CAP)
    end
  end

  # Every write gori makes to a row moves its `last_seen`, and a hit its count too. That is what
  # tells the writer its memo of the list is out of date.
  it "follows a list that another process wrote, whatever its shape" do
    with_store do |store|
      peer = ->(list : String) do
        store.@db.exec("UPDATE probe_issues SET affected = ?, hit_count = hit_count + 1, last_seen = last_seen + 1", list)
      end
      store.upsert_probe_issue(detection("https://a.test/a"))
      store.upsert_probe_issue(detection("https://a.test/b")) # the writer now holds a memo

      peer.call(%([ "https://a.test/a" , "https://a.test/z" ]))
      store.upsert_probe_issue(detection("https://a.test/b"))
      raw_row(store)[0].should eq(["https://a.test/a", "https://a.test/z", "https://a.test/b"].to_json)

      peer.call("{not json")
      store.upsert_probe_issue(detection("https://a.test/c"))
      raw_row(store)[0].should eq(%(["https://a.test/c"]))

      # A list PAST the cap is left as long as it is.
      over = (0...60).map { |i| "https://a.test/o#{i}" }.to_json
      peer.call(over)
      2.times { store.upsert_probe_issue(detection("https://a.test/new")) }
      store.upsert_probe_issue(detection("https://a.test/o3"))
      raw_row(store).should eq({over, 10_i64, Gori::Store::Severity::Low.value, "Title Low"})
    end
  end

  it "starts over after the row was deleted and found again" do
    with_store do |store|
      2.times { |i| store.upsert_probe_issue(detection("https://a.test/#{i}")) }
      store.clear_probe_issues.should be_true
      store.upsert_probe_issue(detection("https://a.test/9"))
      raw_row(store)[0].should eq(%(["https://a.test/9"]))
      raw_row(store)[1].should eq(1)
    end
  end

  it "lists a URL once when its bytes do not survive a JSON round trip" do
    with_store do |store|
      bad = String.new(Bytes[0x68, 0x74, 0x74, 0x70, 0x3a, 0x2f, 0x2f, 0xff, 0x61]) # invalid UTF-8
      store.upsert_probe_issue(detection("https://a.test/ok"))
      4.times { store.upsert_probe_issue(detection(bad)) }
      Array(String).from_json(raw_row(store)[0]).should eq(["https://a.test/ok", bad])
      raw_row(store)[1].should eq(5)
    end
  end

  it "tells a URL from one that holds it, and from one its JSON form looks like" do
    with_store do |store|
      urls = ["https://a.test/ab", "https://a.test/a", "test/a", %(x","https://a.test/b), "https://a.test/b",
              %(https://a.test/"), "https://a.test/", %(https://a.test/\\), "[", "]", "a,", "b"]
      2.times { store.upsert_probe_issues(urls.map { |url| detection(url) }) }
      Array(String).from_json(raw_row(store)[0]).should eq(urls)
      raw_row(store)[1].should eq(urls.size * 2)
    end
  end

  it "keeps severity, title and hit_count as before on a hit that leaves the list alone" do
    with_store do |store|
      store.upsert_probe_issue(detection("https://a.test/x", Gori::Store::Severity::Low))
      store.upsert_probe_issue(detection("https://a.test/x", Gori::Store::Severity::Low))
      store.upsert_probe_issue(detection("https://a.test/x", Gori::Store::Severity::High)) # raises
      store.upsert_probe_issue(detection("https://a.test/x", Gori::Store::Severity::Medium))
      affected, hits, sev, title = raw_row(store)
      affected.should eq(%(["https://a.test/x"]))
      hits.should eq(4)
      sev.should eq(Gori::Store::Severity::High.value)
      title.should eq("Title High")
    end
  end

  it "keeps each (code, host) group's list apart" do
    with_store do |store|
      store.upsert_probe_issues([detection("https://a.test/1"), detection("https://b.test/1", host: "b.test"),
                                 detection("https://a.test/2"), detection("https://b.test/1", host: "b.test")])
      raw_row(store)[0].should eq(%(["https://a.test/1","https://a.test/2"]))
      raw_row(store, host: "b.test")[0].should eq(%(["https://b.test/1"]))
    end
  end
end

# A batch reads and writes each (code, host) once, so nothing but the rules themselves says what a
# row ends up holding. This is those rules, one hit at a time.
private class RowModel
  alias Severity = Gori::Store::Severity

  getter urls : Array(String)
  getter title : String
  getter severity : Severity
  getter evidence : String?
  getter proof : Int64?
  getter hits = 1_i64

  def initialize(d : Gori::Probe::Detection)
    @urls = [d.url]
    @title = d.title
    @severity = d.severity
    @evidence = d.evidence
    @proof = d.proof_flow_id
  end

  def hit(d : Gori::Probe::Detection) : Nil
    @hits += 1
    @urls << d.url if !@urls.includes?(d.url) && @urls.size < Gori::Store::PROBE_AFFECTED_CAP
    raises = d.severity > @severity
    @proof = d.proof_flow_id || @proof if @proof.nil? || raises
    @title, @severity = d.title, d.severity if raises
    unless Gori::Store.accumulate_evidence?(d.code)
      @evidence = d.evidence if @evidence.nil?
      return
    end
    d.evidence.try { |label| add(label, raises) }
  end

  private def add(label : String, raises : Bool) : Nil
    labels = @evidence.try(&.split(", ")) || [] of String
    labels = ([label] | labels).first(Gori::Store::PROBE_EVIDENCE_CAP) if raises && labels.size >= Gori::Store::PROBE_EVIDENCE_CAP
    labels << label if !labels.includes?(label) && labels.size < Gori::Store::PROBE_EVIDENCE_CAP
    @evidence = labels.join(", ")
  end
end

describe "Store#upsert_probe_issues — a batch" do
  it "leaves every row as one hit after another would, across batches of any size" do
    random = Random.new(2399)
    with_store do |store|
      model = {} of {String, String} => RowModel
      40.times do
        batch = Array.new(random.rand(1..30)) do
          code = %w[hsts_missing missing_sri secret_in_body weak_csp].sample(random)
          severity = random.rand(6) == 0 ? Gori::Store::Severity.values.sample(random) : Gori::Store::Severity::Low
          Gori::Probe::Detection.new(code, "headers", "#{random.rand(3)}.test", "https://h/#{random.rand(90)}",
            "Title #{severity}", severity, random.rand(4) == 0 ? nil : "label #{random.rand(20)}",
            flow_id: 1_i64, proof_flow_id: random.rand(5) == 0 ? random.rand(1..9).to_i64 : nil)
        end
        batch.each do |d|
          key = {d.code, d.host}
          (row = model[key]?) ? row.hit(d) : (model[key] = RowModel.new(d))
        end
        store.upsert_probe_issues(batch).should be_true
      end
      stored = store.probe_issues
      stored.size.should eq(model.size)
      stored.each do |issue|
        row = model[{issue.code, issue.host}]
        {issue.hit_count, issue.severity, issue.title, issue.evidence, issue.proof_flow_id, issue.affected}
          .should eq({row.hits, row.severity, row.title, row.evidence, row.proof, row.urls})
      end
    end
  end

  # The claim list of a token arrives joined, and one page visited twice listed its claims twice.
  it "adds each label of a joined list once" do
    with_store do |store|
      3.times { store.upsert_probe_issue(Gori::Probe::Detection.new("jwt_sensitive_claims", "infoleak", "a.test", "https://a.test/", "t", Gori::Store::Severity::Info, "email, roles")) }
      store.upsert_probe_issue(Gori::Probe::Detection.new("jwt_sensitive_claims", "infoleak", "a.test", "https://a.test/", "t", Gori::Store::Severity::Info, "roles, phone"))
      store.probe_issues.map(&.evidence).should eq(["email, roles, phone"])
    end
  end

  it "asks about a suppressed pair only, and writes the rest of the batch" do
    with_store do |store|
      store.upsert_probe_issue(detection("https://a.test/0"))
      store.delete_probe_issue(store.probe_issues.first.id).should be_true
      store.upsert_probe_issues([detection("https://a.test/1"), detection("https://b.test/1", host: "b.test"),
                                 detection("https://a.test/2"), detection("https://a.test/3", code: "weak_csp")]).should be_true
      store.probe_issues.map { |i| {i.code, i.host} }.sort!.should eq([{"hsts_missing", "b.test"}, {"weak_csp", "a.test"}])
    end
  end
end

# The host filter and the dismiss-by-host pair matched case-sensitively, so `A.TEST` found
# none of a.test's open findings.
describe "Store probe issues by host" do
  it "matches a host case-insensitively" do
    with_store do |store|
      store.upsert_probe_issue(detection("https://a.test/0"))
      store.probe_issues(host: "A.TEST").size.should eq(1)
      store.probe_issues_page(nil, "A.Test", limit: 10)[1].should eq(1)
      store.open_probe_issue_count(host: "A.TEST").should eq(1)
      store.dismiss_probe_by_host("A.TEST").should be_true
      store.open_probe_issue_count(host: "a.test").should eq(0)
    end
  end
end
