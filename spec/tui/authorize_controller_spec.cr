require "../spec_helper"
require "../support/fake_host"
require "../support/memory_backend"
require "file_utils"
require "socket"
require "../../src/gori/tui/controllers/authorize_controller"

include Gori::Tui

# `AuthorizeController#run` is where the tab decides what actually leaves the machine, and it
# is the surface with no `Plan` in front of it — `gori run authorize` and MCP `authorize_start`
# both go through `Authorize::Plan.build`, which refuses a set that cannot compare and names
# every flow it declines. The queue had neither check, so it would send.
#
# Nothing here dials: every example is one the controller refuses BEFORE spawning its run
# fiber, which is the property being pinned.

private class AuthorizeFakeHost < FakeHost
  property overlay : Symbol = :none
end

# The two steps the passive watcher and the render tick take, without their fibers.
private class PassiveController < Gori::Tui::AuthorizeController
  def offer(detail : Gori::Store::FlowDetail) : Bool
    accept_seed(detail)
  end

  def readout : String
    passive_readout
  end

  def read(store : Gori::Store, id : Int64) : Gori::Store::FlowDetail?
    passive_read(store, id)
  end
end

# The CA is the slow part of standing a Session up and no example asserts anything about it.
private AUTHORIZE_CTRL_CA_ROOT = File.tempname("gori-authorize-ctrl-ca")
Spec.after_suite { FileUtils.rm_rf(AUTHORIZE_CTRL_CA_ROOT) }

private def with_authorize_controller(&)
  root = File.tempname("gori-authorize-ctrl")
  Dir.mkdir_p(root)
  project = Gori::ProjectRegistry.new(root).temp("authorizectrl")
  session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
    Gori::Proxy::Tls::CertAuthority.load_or_create(AUTHORIZE_CTRL_CA_ROOT), Gori::Verbs.registry, project)
  begin
    host = AuthorizeFakeHost.new(session, :authorize)
    yield Gori::Tui::AuthorizeController.new(host), host, session
  ensure
    session.close
    FileUtils.rm_rf(root) if Dir.exists?(root)
  end
end

# A captured GET. `cookie` nil = a request with no session on it at all — the public page an
# "anonymous" identity cannot change.
private def seed_capture(store : Gori::Store, target : String, cookie : String? = nil) : Int64
  head = String.build do |io|
    io << "GET " << target << " HTTP/1.1\r\nHost: acme.test\r\n"
    io << "Cookie: " << cookie << "\r\n" if cookie
    io << "\r\n"
  end
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: "acme.test", port: 443,
    method: "GET", target: target, http_version: "HTTP/1.1", head: head.to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n".to_slice,
    body: "ok".to_slice, reason: "OK", content_type: "text/plain", duration_us: 1_i64))
  id
end

# A capture aimed at a port on this machine with nothing behind it, so every send fails at
# connect. `unreachable_port` claims a port and closes it.
private def seed_dead_capture(store : Gori::Store, port : Int32, target : String) : Int64
  head = "GET #{target} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nCookie: session=A\r\n\r\n"
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "http", host: "127.0.0.1", port: port,
    method: "GET", target: target, http_version: "HTTP/1.1", head: head.to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n".to_slice,
    body: "ok".to_slice, reason: "OK", content_type: "text/plain", duration_us: 1_i64))
  id
end

# A finished two-identity result, so the sub-cursor has something to walk.
private def two_identity_target : Gori::Authorize::Target
  base_meta = Gori::Repeater::ExchangeMeta.of(200, 40_i64, 1_000_i64, nil)
  base_sum = Gori::Authorize::ResponseSummary.new(200, 40_i64, 0_u64)
  head = "HTTP/1.1 200 OK\r\n\r\n".to_slice
  Gori::Authorize::Target.new(1_i64, "GET", "https://acme.test/orders", [
    Gori::Authorize::Trial.new("as-captured", true, base_meta,
      Gori::Authorize::Verdict::Baseline, nil, base_sum, "req".to_slice, head, "ok".to_slice),
    Gori::Authorize::Trial.new("anonymous", false, base_meta,
      Gori::Authorize::Verdict::Different, "Δ", base_sum, "req".to_slice, head, "ok".to_slice),
  ])
end

private def unreachable_port : Int32
  server = TCPServer.new("127.0.0.1", 0)
  port = server.local_address.port
  server.close
  port
end

# A port that takes each connection and hangs up at once, so every send fails without the two
# seconds Windows spends refusing a closed port. For an example that makes many sends: six
# refusals in a row outlast `drain_until_idle`.
private def with_hangup_port(& : Int32 ->) : Nil
  server = TCPServer.new("127.0.0.1", 0)
  spawn(name: "authorize-hangup") do
    while client = server.accept?
      client.close
    end
  end
  begin
    yield server.local_address.port
  ensure
    server.close
  end
end

# Pump the render loop's drain until the run fiber has sent its terminal marker.
# A deadline rather than a count of ticks: Windows spends about two seconds refusing a loopback
# dial to a closed port, which an example's dead capture is.
private def drain_until_idle(ctrl : Gori::Tui::AuthorizeController) : Nil
  deadline = Time.instant + 10.seconds
  while ctrl.running? && Time.instant < deadline
    ctrl.drain_events
    Fiber.yield
    sleep 5.milliseconds if ctrl.running?
  end
  ctrl.running?.should be_false
end

# A SECOND process editing the same project db — `gori run session add`, MCP
# `create_session_slot`, a second TUI — reaching the row through its own `SessionSlots`.
private def peer_add(session : Gori::Session, slot : Gori::SessionSlot) : Nil
  Gori::SessionSlots.load(session.store).add(slot).should be_true
end

# The other half of the same peer: `gori run session remove`, MCP `delete_session_slot`, a
# second TUI's card — a name the card is still holding leaving the row under it.
private def peer_remove(session : Gori::Session, name : String) : Nil
  Gori::SessionSlots.load(session.store).remove(name).should be_true
end

describe Gori::Tui::AuthorizeController do
  # An identity IS a session slot, and a slot carries the extract rules whose bound values
  # belong to it. The form edits the OVERLAY half and knows nothing about the rule half, so
  # the controller has to carry it across — `gori run session edit` and MCP
  # `update_session_slot` both do. Dropping it silently re-points that slot's `$NAME` at the
  # global binding table at every send seam, with the card still showing the same identity.
  it "keeps a slot's extract-rule membership when the identity form saves an edit" do
    with_authorize_controller do |ctrl, _host, session|
      session.slots.save([
        Gori::SessionSlot.new("admin", set_headers: [{"Cookie", "session=A"}],
          baseline: true, rules: ["SESSION", "CSRF"]),
      ]).should be_true
      ctrl.identities.map(&.name).should eq(["admin"])

      # What the form builds: name + headers, no baseline flag and no rules.
      edited = Gori::Authorize::Identity.new("admin", set_headers: [{"Cookie", "session=B"}])
      ctrl.apply_identity(0, edited).should be_true

      saved = session.slots.slots
      saved.size.should eq(1)
      saved[0].set_headers.should eq([{"Cookie", "session=B"}]) # the edit landed
      saved[0].rules.should eq(["SESSION", "CSRF"])             # …and the membership survived
      saved[0].baseline?.should be_true
      # Through the LIVE registry, so the send seams see both halves.
      Gori::SessionSlots.load(session.store).slots[0].rules.should eq(["SESSION", "CSRF"])
    end
  end

  it "draws the project's session slots as the identities before any run loads them" do
    with_authorize_controller do |ctrl, _host, session|
      session.slots.save([Gori::SessionSlot.new("admin", set_headers: [{"Cookie", "session=A"}], baseline: true)]).should be_true
      backend = MemoryBackend.new(100, 30)
      ctrl.render_body(Gori::Tui::Screen.new(backend), Gori::Tui::Rect.new(0, 0, 100, 30), :body)
      ctrl.view.identities.map(&.name).should eq(["admin"])
      # Drawing does not cache: a slot added before the first run still reaches it.
      session.slots.save([Gori::SessionSlot.new("admin", baseline: true), Gori::SessionSlot.new("guest")]).should be_true
      ctrl.identities.map(&.name).should eq(["admin", "guest"])
    end
  end

  it "names the captured request in the header when no slot is the baseline" do
    with_authorize_controller do |ctrl, _host, session|
      session.slots.save([Gori::SessionSlot.new("bob", set_headers: [{"Cookie", "session=B"}])]).should be_true
      ctrl.render_body(Gori::Tui::Screen.new(MemoryBackend.new(100, 30)), Gori::Tui::Rect.new(0, 0, 100, 30), :body)
      ctrl.view.identities.map(&.name).should eq(["as-captured", "bob"])
    end
  end

  # The same write, against the other half of the row it does not own. The card
  # read-modify-WRITES the whole session-slot row from a list cached at its first read
  # (`@identities_loaded`), and the process's `SessionSlots` object is never re-read — so a
  # slot a PEER process added between the two is deleted by the next card write, silently.
  it "keeps a slot a peer process added when the identity form saves an edit" do
    with_authorize_controller do |ctrl, _host, session|
      session.slots.save([
        Gori::SessionSlot.new("admin", set_headers: [{"Cookie", "session=A"}], baseline: true),
      ]).should be_true
      ctrl.identities.map(&.name).should eq(["admin"]) # the card's list is now cached

      peer_add(session, Gori::SessionSlot.new("staff", set_headers: [{"Cookie", "s=1"}]))

      edited = Gori::Authorize::Identity.new("admin", set_headers: [{"Cookie", "session=B"}])
      ctrl.apply_identity(0, edited).should be_true

      saved = Gori::SessionSlots.load(session.store).slots
      saved.map(&.name).should eq(["admin", "staff"]) # staff survived the card's write
      # …and the edit the operator actually made landed.
      saved[0].set_headers.should eq([{"Cookie", "session=B"}])
      saved.count(&.baseline?).should eq(1)
    end
  end

  # Carrying a peer's slot across cannot become "never delete anything": the card's own list
  # is what the delete is expressed in, so a name it holds must still go when it is dropped.
  it "keeps a peer's slot while still honouring the card's delete" do
    with_authorize_controller do |ctrl, _host, session|
      session.slots.save([
        Gori::SessionSlot.new("admin", set_headers: [{"Cookie", "session=A"}], baseline: true),
        Gori::SessionSlot.new("guest", set_headers: [{"Cookie", "session=G"}]),
      ]).should be_true
      ctrl.identities.map(&.name).should eq(["admin", "guest"])

      peer_add(session, Gori::SessionSlot.new("staff", set_headers: [{"Cookie", "s=1"}]))

      # What the list card publishes after deleting `guest`.
      ctrl.replace_identities([ctrl.identities[0]]).should be_true

      Gori::SessionSlots.load(session.store).slots.map(&.name).should eq(["admin", "staff"])

      # A SECOND write, now that `staff` is part of the card's own list: deleting it must
      # delete it, not carry it back in as if the peer had just added it.
      ctrl.replace_identities([ctrl.identities[0]]).should be_true
      Gori::SessionSlots.load(session.store).slots.map(&.name).should eq(["admin"])
    end
  end

  # …and with an empty project row, where the card's list is the built-in as-captured +
  # anonymous pair rather than anything read from the store.
  it "materialises the built-in defaults without dropping a peer's slot" do
    with_authorize_controller do |ctrl, _host, session|
      ctrl.identities.map(&.name).should eq(["as-captured", "anonymous"]) # project row empty

      peer_add(session, Gori::SessionSlot.new("staff", set_headers: [{"Cookie", "s=1"}]))

      edited = Gori::Authorize::Identity.new("anonymous", remove_headers: ["Cookie"])
      ctrl.apply_identity(1, edited).should be_true

      Gori::SessionSlots.load(session.store).slots.map(&.name)
        .should eq(["as-captured", "anonymous", "staff"])
    end
  end

  # And the mirror of the carry-over: a peer's DELETE is as much a peer edit as its add. The
  # card's cached list still holds the name, so a whole-list save built from it writes the slot
  # back — the peer's delete silently reverted and its overlay selectable again. The merge is
  # three-way: seeded base, the card's list, the freshly reloaded row.
  it "drops a slot a peer deleted instead of writing it back" do
    with_authorize_controller do |ctrl, _host, session|
      session.slots.save([
        Gori::SessionSlot.new("admin", set_headers: [{"Cookie", "session=A"}], baseline: true),
        Gori::SessionSlot.new("guest", set_headers: [{"Cookie", "session=G"}]),
      ]).should be_true
      ctrl.identities.map(&.name).should eq(["admin", "guest"]) # the card's list is now cached

      peer_remove(session, "guest")

      edited = Gori::Authorize::Identity.new("admin", set_headers: [{"Cookie", "session=B"}])
      ctrl.apply_identity(0, edited).should be_true

      saved = Gori::SessionSlots.load(session.store).slots
      saved.map(&.name).should eq(["admin"])                    # the delete stayed a delete
      saved[0].set_headers.should eq([{"Cookie", "session=B"}]) # …and the edit landed
      # The card reads the row it just wrote, so the deleted identity is gone from the tab too.
      ctrl.identities.map(&.name).should eq(["admin"])
    end
  end

  # The one case that leaves the set with no anchor: the slot the peer deleted was the card's
  # baseline. The survivors are then compared with the request as captured, never with whichever
  # of them happens to be first: that hid an IDOR between two saved identities.
  it "falls back to the request as captured when the peer deleted the card's baseline" do
    with_authorize_controller do |ctrl, _host, session|
      session.slots.save([
        Gori::SessionSlot.new("admin", set_headers: [{"Cookie", "session=A"}], baseline: true),
        Gori::SessionSlot.new("guest", set_headers: [{"Cookie", "session=G"}]),
      ]).should be_true
      ctrl.identities.map(&.name).should eq(["admin", "guest"])

      peer_remove(session, "admin")

      edited = Gori::Authorize::Identity.new("guest", set_headers: [{"Cookie", "session=H"}])
      ctrl.apply_identity(1, edited).should be_true

      saved = Gori::SessionSlots.load(session.store).slots
      saved.map(&.name).should eq(["as-captured", "guest"])
      saved.select(&.baseline?).map(&.name).should eq(["as-captured"])
      # The operator's edit, not the copy the reload brought back.
      saved[1].set_headers.should eq([{"Cookie", "session=H"}])
    end
  end

  # The three caches (`@view.identities`, `@identities_loaded`, `@identities_base`) are what the
  # NEXT write is built and merged against, so they may only advance over a write that
  # committed. Advancing them first took the just-deleted name out of the base while it was
  # still in the row: the operator's next edit reloaded it, found it in neither the base nor the
  # list, and appended it as a peer ADD — the refused delete silently undone.
  it "does not advance the card's caches over a write that did not commit" do
    with_authorize_controller do |ctrl, _host, session|
      session.slots.save([
        Gori::SessionSlot.new("admin", set_headers: [{"Cookie", "session=A"}], baseline: true),
        Gori::SessionSlot.new("guest", set_headers: [{"Cookie", "session=G"}]),
      ]).should be_true
      ctrl.identities.map(&.name).should eq(["admin", "guest"])

      session.store.close # every write from here answers "did not commit"

      # What the list card publishes after deleting `guest` — refused, so `guest` is still the
      # row's, and the card must go on showing what the project holds.
      ctrl.replace_identities([ctrl.identities[0]]).should be_false
      ctrl.identities.map(&.name).should eq(["admin", "guest"])
      ctrl.view.identities.map(&.name).should eq(["admin", "guest"])

      # The cost of advancing the base: a SECOND refused edit must still be the same delete,
      # not an edit against a list `guest` has been resurrected into.
      ctrl.replace_identities([ctrl.identities[0]]).should be_false
      ctrl.identities.map(&.name).should eq(["admin", "guest"])
    end
  end

  # One identity is the baseline judged against itself. `Plan` raises `NoIdentities` for it on
  # the other two surfaces; the tab used to run it and report "no identity matched the
  # baseline" — a clean bill of health for a test that compared nothing.
  it "refuses to run a set with nothing to compare against" do
    with_authorize_controller do |ctrl, host, session|
      session.slots.save([Gori::SessionSlot.new("admin",
        set_headers: [{"Cookie", "session=A"}], baseline: true)]).should be_true
      ctrl.seed_flows([seed_capture(session.store, "/admin", "session=A")]).should eq({1, 0})

      ctrl.run(:all)

      ctrl.running?.should be_false
      host.statuses.last.should contain("compares nothing")
      ctrl.view.entries.first.state.should eq(:pending)
    end
  end

  # The identity form refuses a duplicate as you type one; a set that arrived already holding
  # two reached the results table as two rows under one label. `Plan` refuses it headlessly.
  it "refuses to run a set with two identities under one name" do
    with_authorize_controller do |ctrl, host, session|
      session.slots.save([
        Gori::SessionSlot.new("admin", set_headers: [{"Cookie", "a=1"}], baseline: true),
        Gori::SessionSlot.new("Admin", set_headers: [{"Cookie", "b=2"}]),
      ]).should be_true
      ctrl.seed_flows([seed_capture(session.store, "/admin", "session=A")]).should eq({1, 0})

      ctrl.run(:all)

      ctrl.running?.should be_false
      host.statuses.last.should contain("two identities are called")
      ctrl.view.entries.first.state.should eq(:pending)
    end
  end

  # A public page and the built-in "anonymous" identity: removing headers that are not there
  # changes nothing, so every trial would ship byte-identical bytes, every response would match
  # by construction, and the row would read `⚠ 1 same` — a finding manufactured out of nothing.
  it "declines a request no identity would change, and names the reason" do
    with_authorize_controller do |ctrl, host, session|
      ctrl.seed_flows([seed_capture(session.store, "/public")]).should eq({1, 0})
      ctrl.identities.size.should eq(2) # the built-in as-captured + anonymous pair

      ctrl.run(:all)

      ctrl.running?.should be_false
      entry = ctrl.view.entries.first
      entry.state.should eq(:skipped)
      entry.skip_reason.should eq(:no_effect)
      entry.target.should be_nil
      host.statuses.last.should contain("nothing to send")
      host.statuses.last.should contain("no identity changes them")
    end
  end

  # A pre-flight refusal marks nothing — the rows stay unanswered — so an unattended replay
  # that only looks at "is there pending work?" found them again on the very next drain tick,
  # called `run`, was refused, and rewrote the status line for as long as passive stayed on.
  # The set is a property of the SET, so the autorun has to ask about it before it calls `run`.
  it "does not re-fire a refused run on every passive tick" do
    with_authorize_controller do |ctrl, host, session|
      session.slots.save([
        Gori::SessionSlot.new("admin", set_headers: [{"Cookie", "a=1"}], baseline: true),
        Gori::SessionSlot.new("Admin", set_headers: [{"Cookie", "b=2"}]),
      ]).should be_true
      ctrl.seed_flows([seed_capture(session.store, "/admin", "session=A")])
      # A scope include rule, so the readout is past the gate it names first — passive with no
      # scope replays nothing at all, and that is the answer it should give there.
      session.scope.add("include", "host", "acme.test").should be_true
      ctrl.toggle_passive # ON
      before = host.statuses.size

      5.times { ctrl.drain_events }

      ctrl.running?.should be_false
      host.statuses.size.should eq(before) # not one line per tick
      # …and the tab SAYS why, where an operator looking at it can read it.
      ctrl.view.passive_note.not_nil!.should contain("two identities are called")
    end
  end

  # The ⇧X confirm and the identities card checked "not while running" when they opened, so an
  # unattended batch must not start behind them: it would be cleared mid-run, or run under a
  # set the card is about to replace.
  it "holds passive autorun while an Authorize modal is up" do
    with_authorize_controller do |ctrl, host, session|
      port = unreachable_port
      session.scope.add("include", "host", "127.0.0.1").should be_true
      ctrl.seed_flows([seed_dead_capture(session.store, port, "/a")])
      ctrl.toggle_passive # ON

      {:confirm, :authorize_identities, :authorize_identity, :authorize_object_ids}.each do |modal|
        host.overlay = modal
        ctrl.drain_events
        ctrl.running?.should be_false
      end

      host.overlay = :none
      ctrl.drain_events
      ctrl.running?.should be_true
      ctrl.toggle_passive # off, so the settled batch is not re-fired
      drain_until_idle(ctrl)
    end
  end

  it "does not clear the queue under a run that started while the confirm was up" do
    with_authorize_controller do |ctrl, host, session|
      ctrl.seed_flows([seed_dead_capture(session.store, unreachable_port, "/a")])
      host.under_modal = -> { ctrl.run(:all) }

      ctrl.clear

      ctrl.view.size.should eq(1)
      host.statuses.last.should contain("a run is in flight")
      drain_until_idle(ctrl)
    end
  end

  it "stamps a result with the identity set its batch was sent under" do
    with_authorize_controller do |ctrl, _host, session|
      ctrl.seed_flows([seed_dead_capture(session.store, unreachable_port, "/a")])
      ctrl.run(:all)
      # The set changes while the batch is in flight (a peer's slot edit through the same write).
      ctrl.replace_identities([
        Gori::Authorize::Identity.as_captured,
        Gori::Authorize::Identity.new("low-priv", set_headers: [{"Cookie", "session=USER"}]),
      ]).should be_true
      drain_until_idle(ctrl)

      ctrl.view.pending_entries.size.should eq(1) # an old-set verdict is not current
    end
  end

  # A ^X stop outlives its batch so passive cannot re-fire it; switching passive off and on is
  # the documented way to resume, and it has to actually lift the stop.
  it "lifts a settled stop when passive is switched off and on" do
    with_authorize_controller do |ctrl, _host, _session|
      ctrl.toggle_passive    # ON
      ctrl.view.request_stop # what ^X leaves behind once the batch settled
      ctrl.toggle_passive    # off
      ctrl.view.stop_requested?.should be_true
      ctrl.toggle_passive # on
      ctrl.view.stop_requested?.should be_false
    end
  end

  # The catch-up sweep offers the same recent flows every 30 seconds.
  it "counts a flow once, however often passive replay is offered it" do
    with_authorize_controller do |_ctrl, host, session|
      session.scope.add("include", "host", "other.test")
      ctrl = PassiveController.new(host)
      page = session.store.get_flow(seed_capture(session.store, "/a", "s=1")).not_nil!
      gone = session.store.get_flow(seed_capture(session.store, "/logout", "s=1")).not_nil!
      3.times { ctrl.offer(page).should be_false; ctrl.offer(gone).should be_false }
      ctrl.readout.should contain("2 seen · 0 queued · 1 skipped")
      # In scope now: the flow the scope turned away is taken, the sign-out still is not.
      session.scope.add("include", "host", "acme.test")
      ctrl.offer(page).should be_true
      ctrl.offer(gone).should be_false
      ctrl.readout.should contain("2 seen · 1 queued")
    end
  end

  it "reads the body of a flow only when passive replay may take it" do
    with_authorize_controller do |_ctrl, host, session|
      ctrl = PassiveController.new(host)
      ctrl.read(session.store, seed_capture(session.store, "/a", "s=1")).not_nil!.response_body.should eq("ok".to_slice)
      ctrl.read(session.store, seed_capture(session.store, "/logout", "s=1")).not_nil!.response_body.should eq(Bytes.empty)
      # No identity changes it now. One may later.
      ctrl.read(session.store, seed_capture(session.store, "/b")).not_nil!.response_body.should eq("ok".to_slice)
      ctrl.read(session.store, 99_i64).should be_nil
    end
  end

  it "names the answers left to review, with or without a match" do
    with_authorize_controller do |ctrl, host, session|
      server = TCPServer.new("127.0.0.1", 0)
      spawn(name: "authorize-numbers") do
        while client = server.accept?
          same = client.gets.to_s.includes?("/public")
          own = 1002
          while (line = client.gets) && !line.empty?
            own = 1001 if line.starts_with?("Cookie:")
          end
          body = same ? "welcome" : %({"orders":[{"id":#{own},"status":"paid"}]})
          client << "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}"
          client.close
        end
      rescue IO::Error
      end
      ctrl.seed_flows([seed_dead_capture(session.store, server.local_address.port, "/orders")])
      ctrl.run(:all)
      drain_until_idle(ctrl)
      ctrl.view.entries.first.verdict.should eq(:review)
      host.statuses.last.should contain("no identity matched the baseline · 1 to review")

      ctrl.seed_flows([seed_dead_capture(session.store, server.local_address.port, "/public")])
      ctrl.run(:all)
      drain_until_idle(ctrl)
      server.close
      host.statuses.last.should contain("1 identity result matched the baseline · 1 to review — ")
    end
  end

  it "says that an identity was only asked to sign in, in place of a clean result" do
    with_authorize_controller do |ctrl, host, session|
      server = TCPServer.new("127.0.0.1", 0)
      spawn(name: "authorize-expired") do
        while client = server.accept?
          low = false
          while (line = client.gets) && !line.empty?
            low = true if line.includes?("session=LOW")
          end
          client << (low ? "HTTP/1.1 401 X" : "HTTP/1.1 200 X") << "\r\nContent-Length: 2\r\nConnection: close\r\n\r\n" << (low ? "no" : "ok")
          client.close
        end
      rescue IO::Error
      end
      low = Gori::Authorize::Identity.new("low-priv", set_headers: [{"Cookie", "session=LOW"}])
      ctrl.replace_identities([Gori::Authorize::Identity.as_captured, low]).should be_true
      ctrl.seed_flows({"/a", "/b", "/c"}.map { |path| seed_dead_capture(session.store, server.local_address.port, path) }.to_a)
      ctrl.run(:all)
      drain_until_idle(ctrl)
      server.close
      host.statuses.last.should eq("authorize: ran 3 · low-priv was only asked to sign in — session expired?")
    end
  end

  # A batch that compared NOTHING must not summarise as "no identity matched the baseline" —
  # that is the finding this tool exists to give, stated about traffic that produced no
  # response at all. The two ways to end up there are disjoint (the gate refused the send, or
  # the send failed), and a batch can be part one and part the other: testing them separately
  # let exactly that mixture fall through to the clean-sounding line.
  it "says nothing was compared when the gate refused some sends and the rest failed" do
    with_authorize_controller do |ctrl, host, session|
      port = unreachable_port
      session.scope.add("exclude", "string", "/gated").should be_true
      ctrl.seed_flows([
        seed_dead_capture(session.store, port, "/gated"),
        seed_dead_capture(session.store, port, "/dead"),
        seed_dead_capture(session.store, port, "/dead2"),
      ]).should eq({3, 0})

      ctrl.run(:all)
      drain_until_idle(ctrl)

      ctrl.view.blocked_in(ctrl.view.entries.map(&.id).to_set).should eq(1)
      ctrl.view.unanswered_in(ctrl.view.entries.map(&.id).to_set).should eq(2)
      summary = host.statuses.last
      summary.should contain("nothing was compared")
      summary.should contain("refused before the socket")
      summary.should contain("every send failed")
      summary.should_not contain("no identity matched the baseline")
      # Every row says so on its own too — `review` is the word for "there is something here
      # to judge", and there is not.
      ctrl.view.entries.each(&.verdict.should(eq(:error)))
    end
  end

  # …and the refusal is scoped to the identity set that produced it. Adding an identity that
  # sets a session is exactly what makes the row worth trying again, so it must come back as
  # pending rather than staying declined for the session.
  it "re-offers a declined request once the identity set can change it" do
    with_authorize_controller do |ctrl, _host, session|
      ctrl.seed_flows([seed_capture(session.store, "/public")])
      ctrl.run(:all)
      ctrl.view.auto_pending_entries.should be_empty # passive must not re-dispatch it

      ctrl.replace_identities([
        Gori::Authorize::Identity.as_captured,
        Gori::Authorize::Identity.new("low-priv", set_headers: [{"Cookie", "session=USER"}]),
      ]).should be_true

      ctrl.view.auto_pending_entries.size.should eq(1)
      ctrl.view.pending_entries.size.should eq(1)
    end
  end

  # ⇥ moved the identity sub-cursor and nothing moved it back. It WRAPS, so with eight
  # identities configured, stepping back one row meant seven presses — and seven response
  # panes redrawn on the way to the one being read. `move_trial(-1)` was already there; no key
  # reached it.
  #
  # Through `pane_advance`, the focus-ring hook — not a ⇥ arm in `handle_body_key`, which the
  # shell never reaches with that key: the Runner claims ⇥/⇧⇥ for the ring BEFORE the body
  # sees a keystroke, so the arms that used to sit there passed green and did nothing live.
  describe "the identity sub-cursor" do
    it "steps backwards on ⇧⇥ and forwards on ⇥, through the focus ring" do
      with_authorize_controller do |c, _, session|
        id = seed_capture(session.store, "/orders", "session=A")
        c.seed_flows([id])
        entry = c.view.entries.first
        c.view.apply_result(entry.id, two_identity_target)
        c.view.selected_trial.not_nil!.identity.should eq("as-captured")
        c.pane_advance(-1).should be_true
        c.view.selected_trial.not_nil!.identity.should eq("anonymous")
        c.pane_advance(1).should be_true
        c.view.selected_trial.not_nil!.identity.should eq("as-captured")
        # The key itself is NOT a body key any more — the ring owns it.
        c.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::BackTab)).should be_false
      end
    end

    it "lets the ring leave for the tab bar when there is nothing to step through" do
      with_authorize_controller do |c, _, _|
        c.pane_advance(1).should be_false
      end
    end
  end

  # esc was the ONLY way back to the tab bar: ↑ clamped at row 0 and did nothing at all on the
  # empty placeholder, so the key an operator reaches for to walk out of a list read as dead.
  describe "↑ at the top of the list" do
    it "pops focus to the tab bar from the first request, after walking back to it" do
      with_authorize_controller do |c, host, session|
        first = seed_capture(session.store, "/orders", "session=A")
        second = seed_capture(session.store, "/invoices", "session=A")
        c.seed_flows([first, second])
        c.view.move_row(1)

        c.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Up)).should be_true
        host.focus_requests.should be_empty # still inside the list — the cursor moved
        c.view.selected_entry.not_nil!.detail.row.id.should eq(first)

        c.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Up)).should be_true
        host.focus_requests.should eq([:menu])
        c.view.selected_entry.not_nil!.detail.row.id.should eq(first) # cursor stays put
      end
    end

    it "pops focus to the tab bar from the empty placeholder" do
      with_authorize_controller do |c, host, _|
        c.view.any_requests?.should be_false
        c.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Up)).should be_true
        host.focus_requests.should eq([:menu])
      end
    end
  end

  # `#clear` was the one clear-all verb in the app that wiped without asking. It was written
  # menu-only, where opening the menu is itself the deliberate act; `⇧X` made it one keystroke
  # and put it in the same family as History, Probe and ACTIVITY, all of which have always
  # confirmed. The chord and the contract have to arrive together — an operator who learns
  # "⇧X asks first" on three tabs must not find the fourth is the one that does not.
  describe "#clear" do
    it "goes through a danger confirm before emptying the queue" do
      with_authorize_controller do |c, host, session|
        c.seed_flows([seed_capture(session.store, "/orders", "session=A")])
        c.view.any_requests?.should be_true

        c.clear
        # The prompt was raised, and it NAMES what goes — not just "the queue", which
        # understates the identity results that go with it.
        host.confirms.size.should eq(1)
        title, message = host.confirms.first
        title.should eq("CLEAR AUTHORIZE")
        message.should contain("1 request")
        message.should contain("identity")
        # …and the fake host runs the action, so the wipe itself still happened.
        c.view.any_requests?.should be_false
      end
    end

    # No prompt for a no-op, and not silence either: ⇧X is advertised in the body hint now, so
    # a key that answers with nothing at all reads as a key that failed.
    it "says so instead of prompting when the queue is already empty" do
      with_authorize_controller do |c, host, _|
        c.clear
        host.confirms.should be_empty
        host.statuses.last.should contain("nothing to clear")
      end
    end
  end
end

describe "Gori::Tui::AuthorizeController object ids" do
  it "refuses a request it cannot test, in words" do
    with_authorize_controller do |ctrl, host, session|
      ctrl.object_test_seed.should be_nil
      host.statuses.last.should contain("select a request first")
      ctrl.seed_flows([seed_capture(session.store, "/", "s=1")])
      ctrl.object_test_seed.should be_nil
      host.statuses.last.should contain("no path or query value")
    end
  end

  it "runs the test on a new row, and the same row again when it is edited" do
    with_hangup_port do |port|
      with_authorize_controller do |ctrl, host, session|
        ctrl.seed_flows([seed_dead_capture(session.store, port, "/orders/1042")])
        entry, positions = ctrl.object_test_seed.not_nil!
        build = ->(other : String) { Gori::Authorize::ObjectIds::Test.build(positions.last, [{"anonymous", other}], ctrl.identities) }
        ctrl.run_object_test(entry, build.call("2077")).should be_true
        drain_until_idle(ctrl)
        ctrl.view.size.should eq(2)
        row = ctrl.view.selected_entry.not_nil!
        row.object_test.should_not be_nil
        row.target.not_nil!.trials.map(&.object).uniq!.should eq(["1042", "2077"])
        host.statuses.last.should contain("nothing was compared") # every send was hung up on
        entry.target.should be_nil                                # the capture's own row was left alone

        again, _ = ctrl.object_test_seed.not_nil!
        again.should be(row)
        ctrl.run_object_test(again, build.call("3")).should be_true
        drain_until_idle(ctrl)
        ctrl.view.size.should eq(2)
        row.target.not_nil!.trials.map(&.object).uniq!.should eq(["1042", "3"])
      end
    end
  end

  it "skips a row whose identity is gone instead of failing the batch" do
    with_authorize_controller do |ctrl, _host, session|
      ctrl.seed_flows([seed_dead_capture(session.store, unreachable_port, "/orders/1042")])
      entry, positions = ctrl.object_test_seed.not_nil!
      test = Gori::Authorize::ObjectIds::Test.new(positions.last, [{"as-captured", "1042"}, {"gone", "2077"}])
      ctrl.run_object_test(entry, test)
      row = ctrl.view.selected_entry.not_nil!
      row.state.should eq(:skipped)
      row.skip_reason.should eq(:identity_gone)
    end
  end
end
