# Synthetic, local databases only. Build once per revision with
# crystal build --release --no-debug bench/project_search_bench.cr -o bin/project_search_bench
# Run bin/project_search_bench --first for fresh searches over larger files.
# Times exclude setup and debounce. Bytes count Crystal allocations, not SQLite's heap.
require "../src/gori"

private alias Search = Gori::ProjectSearch

private def database(path, count, repeats = 1)
  DB.open("sqlite3:#{path}?journal_mode=wal") do |db|
    Gori::Store::Schema.migrate!(db)
    text = "A short description of the sample product." * repeats
    sig = Gori::Store::BodySignature.build([{Bytes.empty, text.to_slice, "text/plain"}] of Gori::Store::BodySignature::Side)
    db.exec <<-SQL, count, text.to_slice
      WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x + 1 FROM n WHERE x < ?)
      INSERT INTO flows(id, created_at, scheme, host, port, method, target, http_version,
        request_head, response_head, response_body, status, content_type, state)
      SELECT x, x, 'https', 'docs.test', 443, 'GET', '/items/' || x, 'HTTP/1.1',
        x'', x'', ?, 200, 'text/plain', 1 FROM n
      SQL
    db.exec "INSERT INTO body_signatures(flow_id, sig) SELECT id, ? FROM flows", sig
  end
end

private def projects(dir, count, rows)
  source = File.join(dir, "source-#{rows}.db")
  database(source, rows)
  old = Time.utc(2020, 1, 1)
  Array.new(count) do |i|
    path = File.join(dir, "db-#{rows}-#{i}.db")
    File.copy(source, path)
    if i % 10 == 0
      DB.open("sqlite3:#{path}?journal_mode=wal") do |db|
        db.exec("UPDATE flows SET target = '/catalogue' WHERE id = 1")
      end
    end
    # Model cleanly closed projects old enough to have stable timestamps.
    File.utime(old, old, path)
    Gori::Project.new("project #{i}", path)
  end
end

private def sample(label, reps = 7, &)
  yield
  GC.collect
  times = [] of Float64
  bytes = [] of UInt64
  reps.times do
    before = GC.stats.total_bytes
    start = Time.instant
    yield
    times << (Time.instant - start).total_milliseconds
    bytes << GC.stats.total_bytes - before
  end
  puts "#{label.ljust(26)} #{times.sort[reps // 2].round(2)} ms  #{bytes.sort[reps // 2]} B"
end

private def run(projects, needle, expected)
  n = 0
  Search.run(projects, needle) do |result|
    raise result.skipped.to_s if result.skipped?
    n += result.hits.size
  end
  raise "wrong hit count: #{n}" unless n == expected
end

# Each run opens a fresh handle, with no previous search to narrow. The OS
# page cache may be warm. Exercise both full scans and early exits at the cap.
private def first_search(dir)
  [{100_000, 1}, {50_000, 45}, {30_000, 200}].each do |count, repeats|
    path = File.join(dir, "first-#{count}.db")
    database(path, count, repeats)
    label = "#{count // 1000}k (#{File.size(path) // 1_000_000} MB)"
    DB.open("sqlite3:#{path}?journal_mode=wal") do |db|
      db.exec("UPDATE flows SET target = '/catalogue' WHERE id = 1")
    end
    projects = [Gori::Project.new(label, path)]
    sample("#{label} miss") { run(projects, "absentword", 0) }
    sample("#{label} short") { run(projects, "zz", 0) }
    sample("#{label} oldest") { run(projects, "catalogue", 1) }
    sample("#{label} body") { run(projects, "sample", Search::DEFAULT_CAP) }
    sample("#{label} url") { run(projects, "docs", Search::DEFAULT_CAP) }
    DB.open("sqlite3:#{path}?journal_mode=wal") do |db|
      db.exec("UPDATE body_signatures SET sig = NULL WHERE flow_id % 10 = 0")
    end
    sample("#{label} 10% pending") { run(projects, "absentword", 0) }
  end
end

class Gori::Tui::ProjectSearchOverlay
  def bench_search(needle : String, expected = 0)
    @field.value = needle
    start
    while running?
      Fiber.yield
    end
    raise "unexpected results" unless @scanned == @projects.size && @hits == expected && @skipped == 0
  end

  def bench_results(results)
    reset_results
    results.each { |result| absorb(result, @generation) }
  end
end

private def bench_rows
  results = Array.new(1000) do |i|
    project = Gori::Project.new("project #{i}", "/sample/#{i}/project.db")
    hits = Array.new(Search::DEFAULT_CAP) do |id|
      Search::Hit.new(id.to_i64, 0_i64, "GET", "docs.test", "/items/#{id}", 200, nil, Search::Match::Url)
    end
    Search::Result.new(project, hits)
  end
  overlay = Gori::Tui::ProjectSearchOverlay.new(results.map(&.project))
  sample("append 20,000 hits") do
    overlay.bench_results(results)
    raise "lost selection" unless overlay.selected_pick == {results.first.project, 0_i64}
  end
end

private def bench_overlay(dir)
  many = projects(dir, 150, 40)
  large = projects(dir, 3, 20_000)
  sample("150 projects, short") { run(many, "zz", 0) }
  sample("150 projects, miss") { run(many, "absentword", 0) }
  sample("150 projects, encoded") { run(many, "/상품/정보 검색", 0) }
  sample("150 projects, capped") { run(many, "docs.test", many.size * Search::DEFAULT_CAP) }
  sample("3 x 20k rows, miss") { run(large, "absentword", 0) }
  sample("3 x 20k rows, short") { run(large, "zz", 0) }
  overlay = Gori::Tui::ProjectSearchOverlay.new(many)
  needle = "absent"
  overlay.bench_search(needle)
  sample("150 projects, refine") do
    needle += "x"
    overlay.bench_search(needle)
  end
  # One hit in every tenth project. Count the first search and three extensions.
  sample("4 searches, 10% match", 3) do
    %w[cata catal catalo catalog].each { |term| overlay.bench_search(term, 15) }
  end
  bench_rows
end

dir = File.tempname("gori-picker-bench")
Dir.mkdir(dir)
begin
  ARGV.includes?("--first") ? first_search(dir) : bench_overlay(dir)
ensure
  FileUtils.rm_rf(dir)
end
