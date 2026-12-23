# Integration specs use the full application and its fixtures. For isolated
# units require support/unit and the source under test directly.
require "./support/unit"
require "../src/gori"
require "./support/settings"
require "./support/store"
require "./support/capturing_log"

# A masked header carries a tag once the process holds the salt (`Redact.mask`), and any example
# that redacts a body mints one. Without this, `[REDACTED]` or `[REDACTED:<tag>]` depended on
# which examples ran first. One that wants tags sets a salt of its own.
Spec.before_each { Gori::Redact.salt = "" }

# Does anything accept a TCP connection on `host:port`? `TCPSocket.new` alone cannot say on
# macOS 27: a REFUSED connect comes back as a socket (Crystal's event loop reads the second
# `connect()`'s EISCONN as success), so a spec asserting "this port is closed" by expecting it to
# raise passes a listener that is still up and fails one that is down. Asking for the peer
# address is what tells the two apart. Raw on purpose: `Upstream.dial` would answer through the
# process's host overrides and upstream routes, which is not the question.
def tcp_port_accepts?(host : String, port : Int32) : Bool
  sock = TCPSocket.new(host, port, connect_timeout: 2.seconds)
  begin
    sock.remote_address
    true
  ensure
    sock.close
  end
rescue
  false
end

# Two connected stream sockets, for an example that needs real fds talking to each other.
# Loopback TCP rather than `UNIXSocket.pair`, which has no Windows implementation.
def stream_pair : {TCPSocket, TCPSocket}
  server = TCPServer.new("127.0.0.1", 0)
  begin
    pair = {TCPSocket.new("127.0.0.1", server.local_address.port), server.accept}
  ensure
    server.close
  end
  pair.each(&.tcp_nodelay = true)
  pair
end

# A FIFO with `cat` on the read end: `flock` on it fails ENOTSUP on macOS — the errno an NFS
# `nolocks` or FUSE mount gives — and opening it for writing returns once `cat` has it open.
# Linux flock(2) accepts a FIFO, so there the lock is simply taken and an example would pass
# with or without the fix it pins: probe first and mark it pending rather than let it read as
# coverage. The probe keeps its write end open across the block, or `cat` would see EOF.
def with_unlockable_lock_file(path : String, file = __FILE__, line = __LINE__, &)
  posix_only!("mkfifo", file, line)
  File.delete?(path)
  Process.run("mkfifo", [path]).success?.should be_true
  reader = Process.new("cat", [path], output: Process::Redirect::Close)
  probe = File.open(path, "w")
  begin
    flock_works = begin
      probe.flock_exclusive(blocking: false)
      probe.flock_unlock
      true
    rescue ex : IO::Error
      raise ex if Gori::OpenLock.contention?(ex)
      false
    end
    pending!("flock succeeds on a FIFO here; no non-EAGAIN errno to exercise", file, line) if flock_works
    yield
  ensure
    probe.close rescue nil
    reader.terminate(graceful: false) rescue nil
    reader.wait
  end
end

# The chord a keypress ACTUALLY produces, built the way the TUI builds it: a Termisu key
# event run through `Keybind.from_event`, never a hand-spelled `Verb::Chord.new`.
#
# Why the detour matters: `Verb::Chord.new("X")` looks like ⇧X, satisfies an equality
# assertion against a declaration spelled the same way, and never fires — the event path
# normalises a typed capital to shift+lowercase, so nothing ever asks the keymap for a chord
# whose key is "X". Asserting a declaration against a hand-written twin of itself is what
# let a dead binding ship once (see the note in spec/verbs/activity_spec.cr). Every binding
# assertion in spec/verbs/ therefore goes through this helper: `typed_chord("f", shift: true)`
# is what pressing ⇧F yields, `typed_chord("X")` is what typing a capital X yields (the same
# chord), `typed_chord("enter")` a named key, `typed_chord("p", ctrl: true)` a control chord.
#
# Raises when the event maps to no chord at all — a helper that quietly substituted a
# hand-built chord there would reintroduce exactly the blind spot it exists to close.
def typed_chord(key : String, *, ctrl = false, alt = false, shift = false) : Gori::Verb::Chord
  mods = Termisu::Input::Modifier::None
  mods |= Termisu::Input::Modifier::Ctrl if ctrl
  mods |= Termisu::Input::Modifier::Alt if alt
  mods |= Termisu::Input::Modifier::Shift if shift
  Gori::Tui::Keybind.from_event(typed_key_event(key, mods, ctrl: ctrl, shift: shift)) ||
    raise("typed_chord: #{key.inspect} (ctrl=#{ctrl} alt=#{alt} shift=#{shift}) maps to no chord")
end

TYPED_NAMED_KEYS = {
  "enter" => Termisu::Input::Key::Enter, "escape" => Termisu::Input::Key::Escape,
  "tab" => Termisu::Input::Key::Tab, "up" => Termisu::Input::Key::Up,
  "down" => Termisu::Input::Key::Down, "left" => Termisu::Input::Key::Left,
  "right" => Termisu::Input::Key::Right, "backspace" => Termisu::Input::Key::Backspace,
  "space" => Termisu::Input::Key::Space,
}

# The Termisu event a terminal delivers for `key` under `mods` — the half of `typed_chord`
# that knows what real input looks like.
private def typed_key_event(key : String, mods : Termisu::Input::Modifier, *, ctrl : Bool, shift : Bool) : Termisu::Event::Key
  if key == "tab" && shift
    # Legacy terminals deliver ⇧Tab as its own key, which the event path maps to no chord:
    # a binding spelled shift+tab is dead, and typed_chord says so by raising.
    return Termisu::Event::Key.new(Termisu::Input::Key::BackTab, mods, nil)
  end
  if named = TYPED_NAMED_KEYS[key]?
    return Termisu::Event::Key.new(named, mods, nil)
  end
  raise "typed_chord: #{key.inspect} is neither a named key nor one character" unless key.size == 1
  c = key[0]
  # Shift on a letter is a real event; shift on a symbol or digit is not — the terminal
  # sends the shifted CHARACTER ('?' for ⇧/, '!' for ⇧1) with no modifier, so a chord
  # spelled that way can never be pressed. Refuse rather than certify it.
  if shift && !c.ascii_letter?
    raise "typed_chord: shift+#{key.inspect} is not an event a terminal sends; spell the shifted character itself"
  end
  # A shifted letter arrives as the lowercase key with Shift and the uppercase char (the
  # shape `Keybind.from_event` documents); a typed capital arrives as the capital itself
  # with no modifier. Ctrl+letter carries no char, matching the parser branch.
  char = ctrl ? nil : (shift ? c.upcase : c)
  Termisu::Event::Key.new(Termisu::Input::Key.from_char(c.downcase), mods, char)
end

# `typed_chord(letter, shift: true)` for the ⇧-letter case, kept under its older name.
def shift_chord(letter : Char) : Gori::Verb::Chord
  typed_chord(letter.downcase.to_s, shift: true)
end

# A typed key for the hex editor (`hex_key` → `HexEdit#handle_key`).
def hex_ev(c : Char) : Termisu::Event::Key
  Termisu::Event::Key.new(Termisu::Input::Key.from_char(c), Termisu::Input::Modifier::None, c)
end

def hex_ev(k : Termisu::Input::Key) : Termisu::Event::Key
  Termisu::Event::Key.new(k, Termisu::Input::Modifier::None, nil)
end

# Every line the response pane is showing, materialised — through `resp_line_source`, the one
# definition of what that pane holds.
def resp_lines(view : Gori::Tui::RepeaterView) : Array(String)
  size, line_at = view.resp_line_source
  (0...size).map { |i| line_at.call(i) }
end

# The scope decision for a spec that is exercising something OTHER than the scope gate
# (payload generation, host overrides, engine plumbing). `Gori::Outbound` is a required
# constructor argument on every active sender — that is the whole point of the seam — so
# specs need an explicit "no project, nothing to gate against" decision rather than a nil.
# Specs that DO exercise the gate build a real Outbound over a real Scope; see
# spec/outbound_spec.cr.
def ungated_outbound : Gori::Outbound
  Gori::Outbound.waived(nil, Gori::Outbound::Reason::NoProject)
end

# Refuse every write of the project's active-view pointer (`SavedViews::ACTIVE_KEY`), the shape
# of a busy store for that one setting, until `unblock_active_view_writes`.
def block_active_view_writes(store : Gori::Store) : Nil
  {"insert", "update"}.each do |op|
    store.@db.exec("CREATE TRIGGER block_active_view_#{op} BEFORE #{op.upcase} ON settings " \
                   "WHEN NEW.key = '#{Gori::SavedViews::ACTIVE_KEY}' BEGIN SELECT RAISE(ABORT, 'blocked'); END")
  end
end

def unblock_active_view_writes(store : Gori::Store) : Nil
  {"insert", "update"}.each { |op| store.@db.exec("DROP TRIGGER block_active_view_#{op}") }
end

# The MCP tool facade over a store, built the way `gori mcp` builds it for a bound project:
# actions allowed, upstream verification off. `allow_actions: false` is the --read-only
# surface. Typed to a Store so a file that builds its Tools from a Project keeps its own.
def tools_for(store : Gori::Store, allow_actions = true, verify_upstream = false) : Gori::MCP::Tools
  Gori::MCP::Tools.new(store, allow_actions: allow_actions, verify_upstream: verify_upstream)
end

# Every row of an offset-paged MCP list: the block fetches the page at an offset, and the rows
# under `key` are collected by following the `next_offset` each page hands back (null exactly
# when `has_more` is false), so the page's own continuation is what is walked, not a derived one.
def mcp_page_rows(key : String, & : Int32 -> JSON::Any) : Array(JSON::Any)
  rows = [] of JSON::Any
  offset = 0
  loop do
    page = yield offset
    rows.concat(page[key].as_a)
    nxt = page["next_offset"].as_i?
    nxt.nil?.should eq(!page["has_more"].as_bool)
    break unless nxt
    nxt.should be > offset
    offset = nxt
  end
  rows
end

# Hand a fresh value to a new fiber. An origin loop in this tree passes the accepted
# socket to its fiber one of two ways, and never through a block that names the loop
# variable:
#
#     while accepted = server.accept?
#       spawn_with(accepted) do |conn|   # a body of its own
#     — or —
#       spawn serve(accepted)            # a call: `spawn` evaluates the ARGUMENTS first
#
# because a `spawn do … conn … end` (or `spawn { … conn … }`) block captures the LOOP
# VARIABLE by reference, and the next `accept?` reassigns it before the fiber runs. Two clients dialling back to back then
# both get served on the second socket while the first is never read: the engine under
# test blocks on it until the GC finalises the orphaned socket, which is why one discover
# example cost 30 s inside the full suite and 1 s alone. AGENTS.md lists the same trap for
# `proxy/server.cr`. A method parameter is a fresh binding per call, so the block here
# closes over this call's value and nothing else.
def spawn_with(value : T, &block : T -> Nil) : Nil forall T
  spawn { block.call(value) }
end

{% unless flag?(:win32) %}
  # `dup(2)` is not in Crystal's LibC bindings; one line binds it for the helper below.
  lib LibC
    fun dup(fd : Int) : Int
  end
{% end %}

# Run the block with STDOUT pointed at /dev/null — for driving a `gori run` entry point whose
# normal output is the help page, when the example is about a side effect and not the page.
# Windows runs it unsilenced: its STDOUT is a handle, not an fd to `dup`, and the noise is
# only cosmetic.
def stdout_silenced(&)
  {% if flag?(:win32) %}
    yield
  {% else %}
    STDOUT.flush
    saved = LibC.dup(STDOUT.fd)
    File.open(File::NULL, "w") { |null| STDOUT.reopen(null) }
    begin
      yield
    ensure
      STDOUT.flush
      STDOUT.reopen(IO::FileDescriptor.new(saved))
    end
  {% end %}
end

# Run the block with STDOUT pointed at a file and return what it wrote — for driving a
# `gori run` entry point in-process and reading its answer. Pending on Windows, where
# `stdout_silenced` cannot redirect either.
def stdout_captured(&) : String
  {% if flag?(:win32) %}
    pending!("STDOUT is a handle on Windows, not an fd to dup")
  {% else %}
    path = File.tempname("gori-stdout", ".out")
    STDOUT.flush
    saved = LibC.dup(STDOUT.fd)
    File.open(path, "w") { |f| STDOUT.reopen(f) }
    begin
      yield
    ensure
      STDOUT.flush
      STDOUT.reopen(IO::FileDescriptor.new(saved))
    end
    File.read(path).tap { File.delete?(path) }
  {% end %}
end

# Reads a request head off a test origin's connection before it answers. Windows answers a
# close over unread bytes with an RST, which throws the reply away before the client reads it.
def drain_request_head(io : IO) : Nil
  while (line = io.gets) && !line.empty?
  end
end
