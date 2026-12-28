require "./settings_defaults"
require "../../src/gori/store"

# A Repeater tab AT an explicit id, created now. Since V40 `repeaters.id` is never handed out
# twice, so a spec that pins a guard against a REUSED id plants the successor itself: the shape a
# project that reused ids before its upgrade can still hold.
def plant_repeater_at(store : Gori::Store, id : Int64, target : String, request : String,
                      position : Int32 = 0) : Int64
  now = (Time.utc - Time::UNIX_EPOCH).total_microseconds.to_i64
  store.@db.exec("INSERT INTO repeaters (id, created_at, updated_at, target, request, position) " \
                 "VALUES (?, ?, ?, ?, ?, ?)", id, now, now, target, request.to_slice, position)
  id
end

# Rewrite `table`'s stored CREATE text into one gori never wrote but SQLite accepts: the rowid
# clause lowercased, and a table CHECK that spells the uppercase phrase inside a string literal —
# true for every row as written. An AUTOINCREMENT edit that went by the phrase alone would land in
# the CHECK and fail every row. The shape a crafted `.gori` archive can carry past an import's
# `quick_check`.
def plant_crafted_create(c : DB::Connection, table : String) : Nil
  c.as(SQLite3::Connection).gori_swap_defensive(false)
  cookie = c.scalar("PRAGMA schema_version").as(Int64)
  c.exec("PRAGMA writable_schema = ON")
  c.exec("UPDATE sqlite_master SET sql = substr(replace(sql, 'INTEGER PRIMARY KEY', 'integer primary key'), 1, " \
         "length(sql) - 1) || ', CHECK (length(''INTEGER PRIMARY KEY'') = 19))' WHERE type = 'table' AND name = ?", table)
  c.exec("PRAGMA schema_version = #{cookie + 1}")
  c.exec("PRAGMA writable_schema = OFF")
end

# Commit the fixture schema once instead of syncing every DDL statement.
# Use the transaction's connection even when the caller passes a pool.
# Callers still plant their own rows and run any real upgrades separately.
def install_legacy_schema(db : DB::Database | DB::Connection, version : Int32) : Nil
  db.transaction do |tx|
    conn = tx.connection
    Gori::Store::Schema::MIGRATIONS[0...version].each do |statements|
      statements.each { |sql| conn.exec(sql) }
    end
    conn.exec("PRAGMA user_version = #{version}")
  end
end

# Migrate an empty database once per spec process, on first use. Copy only
# the closed database bytes. Every example still opens its own file, pool
# and writer, including nested calls and examples that change the schema.
# Tests of the migration path itself create their databases directly.
module EmptyStoreFixture
  # Session.open needs a path so it can open the store with its own channels.
  def self.seed(path : String) : Nil
    File.write(path, image.to_slice, perm: 0o600)
  end

  def self.open : {Gori::Store, String}
    bytes = image.to_slice
    file = File.tempfile("gori-spec", ".db")
    begin
      file.write(bytes)
    ensure
      file.close
    end
    {Gori::Store.open(file.path), file.path}
  rescue ex
    delete_db_files(file.path) if file
    raise ex
  end

  private class_getter image : String do
    path = File.tempname("gori-spec-empty", ".db")
    begin
      Gori::Store.open(path, background_index: false).close
      if File.info?("#{path}-wal").try(&.size.positive?)
        raise "empty spec database still has uncheckpointed WAL data"
      end
      File.read(path)
    ensure
      delete_db_files(path)
    end
  end
end

# A throwaway on-disk Store for one example: opened on a fresh temp path, closed and
# deleted (with its WAL/SHM sidecars) on the way out, whether or not the block raised. This
# is the harness behind most store-backed examples in the tree; it used to be pasted into
# ~120 spec files. A file that needs something this shape cannot give (a Project alongside
# the store, an event channel, a retention knob, an Env layer restored on exit) keeps a
# file-private `with_store` of its own — a top-level `private def` shadows this one inside
# that file only, so the two never collide.
#
# The teardown runs after the `rescue`, never in an `ensure`: on Windows a fiber switch while an
# exception unwinds (`Store#close` waits on the writer fiber) ends the process without a word, so
# an example that failed, or went pending, inside the store took the rest of its file with it.
def with_store(&)
  store, path = EmptyStoreFixture.open
  raised = run_capturing { yield store }
  store.close
  delete_db_files(path)
  raise raised if raised
end

# One page of a saved fuzz run with every column (request/response BLOBs included), in the
# store's `idx, id` order — collected from the production `Store#each_fuzz_result_page`.
def fuzz_result_page(store : Gori::Store, run_id : Int64, limit : Int32 = 200,
                     offset : Int32 = 0) : Array(Gori::Store::FuzzResultRecord)
  rows = [] of Gori::Store::FuzzResultRecord
  store.each_fuzz_result_page(run_id, limit, offset.to_i64) { |row| rows << row }
  rows
end

# Runs the block and hands back what it raised, so a teardown that switches fibers can run once
# the exception has finished unwinding (see `with_store`), and re-raise it after.
def run_capturing(&) : Exception?
  yield
  nil
rescue ex
  ex
end

# Deletes a throwaway database, its WAL/SHM sidecars and open lock. Windows will not delete a file that
# is still open, and a read after `Store#close` reopens the pool (a known store bug; an example
# that closes its store to make writes fail reads after it), so there the files are left in
# the temp dir rather than failing an example on its teardown.
def delete_db_files(path : String) : Nil
  {path, "#{path}-wal", "#{path}-shm", path + Gori::OpenLock::SUFFIX}.each do |file|
    {% if flag?(:win32) %}
      File.delete?(file) rescue nil
    {% else %}
      File.delete?(file)
    {% end %}
  end
end

# Hand `table`'s next insert the id `max(id)+1` again, the way every capture was allocated
# before V39. `flows` and `h2_connections` are AUTOINCREMENT now, so an id is never issued twice
# — but the guards #1342 put in each consumer of a flow id stay, as defence in depth, and a spec
# that proves one needs a reused id to prove it against. With no `sqlite_sequence` row SQLite
# falls back to the largest rowid, so call this after the delete and before the insert that
# should take the id back.
def reissue_rowids(store : Gori::Store, table : String = "flows") : Nil
  store.@db.exec("DELETE FROM sqlite_sequence WHERE name = ?", table)
end

# `with_store` for an example that writes the project env or bindings layer: the
# process-global `Settings.project_env_vars` and `Env.layer` are put back on the way out
# and the highlight revision bumped, so a `$KEY` an example set cannot leak into the next
# file's expansions. Used to be pasted into six spec/mcp files.
def with_store_env(&)
  store, path = EmptyStoreFixture.open
  prev_env = Gori::Settings.project_env_vars
  prev_layer = Gori::Env.layer
  raised = run_capturing { yield store } # not an `ensure`: see `with_store`
  Gori::Env.layer = prev_layer
  Gori::Settings.project_env_vars = prev_env
  Gori::Env.bump_highlight_rev
  store.close
  delete_db_files(path)
  raise raised if raised
end
