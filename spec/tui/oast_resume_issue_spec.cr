require "../spec_helper"
require "../support/fake_host"
require "../support/memory_backend"
require "file_utils"

include Gori::Tui

# Two holes in the OAST tab, both of them in the path from "a callback landed" back to
# "therefore this is a finding".
#
# RESUME. `oast_sessions` has always stored the correlation id, the poll secret and the
# interactsh RSA private key — everything needed to keep a registration alive across a
# restart — and the controller read those rows for exactly ONE thing: the provider label to
# print in the table. `^R` always registered afresh, and `^X` (and `stop_all`, which runs on
# quit and on leaving a project) deregistered. So every payload the operator had planted died
# with the process, in the one workbench whose findings arrive hours after the request that
# caused them. These examples pin the new contract: stopping keeps the session, resuming
# reuses its row, and a resumed session never forks its callback history into a second one.
#
# ISSUES. The guide has linked "promote a confirmed callback into an Issue" since the tab
# shipped; nothing implemented it. `issue.create` resolves through History's selected FLOW ids
# and a callback is not a flow, so the only way to record the strongest evidence gori produces
# was to retype it. `callback_issue_draft` is that link.

# A Provider that never touches a socket. `poll` returns nothing, so the Poller the resume
# path starts spins harmlessly instead of dialling a host that does not exist.
private class SilentProvider < Gori::Oast::Provider
  def initialize(host : String = "https://oast.test")
    super(Gori::Oast::ProviderKind::Interactsh, host, nil)
  end

  def register(http : Gori::Oast::Http) : Gori::Oast::Session
    raise "not used"
  end

  def generate_payload(session : Gori::Oast::Session) : String
    "#{session.correlation_id}abcdefghijklm.oast.test"
  end

  def poll(http : Gori::Oast::Http, session : Gori::Oast::Session) : Array(Gori::Oast::Interaction)
    [] of Gori::Oast::Interaction
  end

  # It stands in for interactsh, which has a real `POST /deregister` — so it must SAY so.
  # `Provider#deregisters?` defaults to false precisely so a backend without a teardown is
  # reported as one, and a double that inherits the default is modelling BOAST, not the
  # flagship. `NoDeregisterProvider` below is the double for that case.
  def deregisters? : Bool
    true
  end
end

# The backend that registers server-side state and offers NO way to release it: BOAST derives
# the id from the secret and keeps serving it. This is `Provider`'s default, and it is why the
# default is false — for four of the five backends `release` used to return true without a
# packet leaving the process, while the docs promised the payloads stopped resolving.
private class NoDeregisterProvider < SilentProvider
  def deregisters? : Bool
    false
  end
end

# A provider whose deregister RAISES — which interactsh's really does, for any status outside
# its accepted set. `Provider#deregister` is documented "best effort, never raises" and four of
# the five honour that; the flagship is the one that does not, and it is the one whose
# server-side state a release is actually trying to drop.
private class RefusingProvider < SilentProvider
  def deregister(http : Gori::Oast::Http, session : Gori::Oast::Session) : Nil
    raise Gori::Error.new("interactsh deregister failed: HTTP 503")
  end
end

# The registration result a resume produces, with a caller-chosen provider.
private def resumed_reg_with(provider : Gori::Oast::Provider, session : Gori::Oast::Session,
                             key : String) : OastController::RegOk
  OastController::RegOk.new(session, provider, key, nil, "House interactsh", false, resumed: true)
end

# The deregister runs on a detached fiber, so the outcome lands on a LATER tick — exactly as it
# does in the live loop. Pump the drain until it does (or give up, so a broken future never
# hangs the suite).
private def settle_release(controller : OastController) : Nil
  20.times do
    Fiber.yield
    controller.drain_events
  end
end

private RESUME_CA_ROOT = File.tempname("gori-oast-resume-ca")
Spec.after_suite { FileUtils.rm_rf(RESUME_CA_ROOT) }

# A real Session with ONE project-scoped provider and ONE persisted OAST session against it —
# the state a reopened project is actually in, which is the state resume exists to serve.
# An endpoint a resume can dial without reaching anything: a loopback listener that hangs up on
# every connection. `resume_session` builds a REAL provider from the row, so the one request it
# makes has to fail at once and stay off every proxy (loopback is always dialed direct). A
# public-looking name resolved later, from a fiber that outlived its example, and went out
# through the upstream proxy the next spec file configured (spec/discover/sender_spec.cr, run
# in one process). The listener is held for the whole run: a probed-and-closed port went back
# to the kernel, a later spec's server was handed it, and the deregister sat out its 20s TLS
# read instead of failing. (A bound socket that never listens is refused on Linux but times
# out on macOS.)
private CLOSED_SERVER = TCPServer.new("127.0.0.1", 0).tap do |server|
  spawn(name: "oast-resume-closed-endpoint") do
    while client = server.accept?
      client.close
    end
  end
end
private CLOSED_ENDPOINT = "https://127.0.0.1:#{CLOSED_SERVER.local_address.port}"

# Wait out every register/resume round trip still in flight, so its fiber ends inside the
# example that started it. Bounded, so a broken future fails the example rather than the suite.
private def settle_registrations(controller : OastController) : Nil
  500.times do
    break if controller.@registering.empty?
    sleep 10.milliseconds
    controller.drain_events
  end
end

private def with_oast_controller(&)
  root = File.tempname("gori-oast-resume")
  Dir.mkdir_p(root)
  project = Gori::ProjectRegistry.new(root).temp("oastresume")
  session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
    Gori::Proxy::Tls::CertAuthority.load_or_create(RESUME_CA_ROOT), Gori::Verbs.registry, project)
  begin
    pid = session.store.insert_oast_provider("House interactsh", "interactsh",
      "https://oast.test", nil, true, 0)
    sid = session.store.insert_oast_session(pid, "interactsh", "https://oast.test",
      "c0rr3lat10n", "s3cret", nil, nil)
    host = FakeHost.new(session, :oast)
    controller = OastController.new(host)
    yield controller, host, session, sid, pid
  ensure
    # Nothing an example starts may outlive it: a poller keeps polling on its interval and a
    # resume fiber dials once, both long after the next example has reconfigured the process.
    if c = controller
      settle_registrations(c) # before stop_all, which cancels (and forgets) what is in flight
      c.stop_all
    end
    session.close
    FileUtils.rm_rf(root) if Dir.exists?(root)
  end
end

private def interaction(n : Int32, raw : String? = nil) : Gori::Oast::Interaction
  Gori::Oast::Interaction.new(
    unique_id: "uid-#{n}",
    protocol: "dns",
    method: "A",
    source_ip: "203.0.113.#{n}",
    full_id: "c0rr3lat10n#{n}.oast.test",
    raw_request: raw || ";; QUESTION SECTION:\n;c0rr3lat10n#{n}.oast.test. IN A",
    raw_response: ";; ANSWER SECTION:\nc0rr3lat10n#{n}.oast.test. 60 IN A 203.0.113.1",
    at: Time.utc(2026, 8, 6, 12, 0, n))
end

private def deliver(controller : OastController, sid : Int64, i : Gori::Oast::Interaction) : Nil
  controller.@oast_events.send(Gori::Oast::CallbackEvent.new(sid, i))
  controller.drain_events
end

# The registration result a resume produces, pushed through the SAME channel a fresh register
# uses — `apply_registration` is the only place that decides whether a row is inserted, and
# reaching it this way is reaching it the way the resume fiber does.
private def resumed_reg(controller : OastController, session : Gori::Oast::Session,
                        key : String) : OastController::RegOk
  OastController::RegOk.new(session, SilentProvider.new, key, nil, "House interactsh", false,
    resumed: true)
end

describe "Gori::Tui::OastController — resuming a persisted listener" do
  it "reuses the session's own row instead of forking a second one" do
    with_oast_controller do |controller, host, session, sid, pid|
      # A callback already on file against this session — the history a resume must land back
      # on top of, rather than beside.
      deliver(controller, sid, interaction(1))
      session.store.oast_callbacks_since(0_i64).size.should eq(1)

      engine_session = Gori::Oast::Session.new(sid, Gori::Oast::ProviderKind::Interactsh,
        "https://oast.test", "c0rr3lat10n", "s3cret", registered: true)
      controller.@reg_events.send(resumed_reg(controller, engine_session, "p_#{pid}"))
      controller.drain_events

      # The defect this guards: an insert here would file every future interaction under a new
      # session id, leaving the row that owns the PLANTED payloads frozen at its old count.
      session.store.oast_sessions.size.should eq(1)
      session.store.oast_sessions.first.id.should eq(sid)
      controller.@listeners.map(&.session.id).should eq([sid])
      host.statuses.last.should contain("resumed")
      # It names the history, because that history is the reason to resume this one and not
      # start a fresh listener.
      host.statuses.last.should contain("1 callbacks so far")

      controller.stop_all
    end
  end

  it "still inserts a row for a genuinely fresh registration" do
    with_oast_controller do |controller, _host, session, _sid, pid|
      engine_session = Gori::Oast::Session.new(0_i64, Gori::Oast::ProviderKind::Interactsh,
        "https://oast.test", "fresh-corr", "fresh-sec", registered: true)
      controller.@reg_events.send(OastController::RegOk.new(engine_session, SilentProvider.new,
        "p_#{pid}", pid, "House interactsh", false))
      controller.drain_events

      session.store.oast_sessions.size.should eq(2)
      session.store.oast_sessions.map(&.correlation_id).should contain("fresh-corr")

      controller.stop_all
    end
  end

  # A session row that did not commit can never be resumed, and its callbacks would be filed
  # under session_id 0 — so the fresh registration is released rather than run.
  it "does not listen on a fresh registration whose session row did not commit" do
    with_oast_controller do |controller, host, session, _sid, pid|
      session.store.@db.exec("CREATE TRIGGER block_oast_sessions BEFORE INSERT ON oast_sessions " \
                             "BEGIN SELECT RAISE(ABORT, 'blocked'); END")
      engine_session = Gori::Oast::Session.new(0_i64, Gori::Oast::ProviderKind::Interactsh,
        "https://oast.test", "fresh-corr", "fresh-sec", registered: true)
      controller.@reg_events.send(OastController::RegOk.new(engine_session, SilentProvider.new,
        "p_#{pid}", pid, "House interactsh", false))
      controller.drain_events

      controller.@listeners.should be_empty
      host.statuses.last.should contain("NOT saved")
    end
  end

  # Disabling a provider drops it from every picker, so a listener left running on it could
  # never be stopped again.
  it "stops the listener of a provider it disables" do
    with_oast_controller do |controller, _host, _session, sid, pid|
      controller.on_enter
      controller.@providers.first.key.should eq("p_#{pid}")
      engine_session = Gori::Oast::Session.new(sid, Gori::Oast::ProviderKind::Interactsh,
        "https://oast.test", "c0rr3lat10n", "s3cret", registered: true)
      controller.@reg_events.send(resumed_reg(controller, engine_session, "p_#{pid}"))
      controller.drain_events
      controller.@listeners.size.should eq(1)

      controller.toggle_provider
      controller.@providers.first.enabled.should be_false
      controller.@listeners.should be_empty
    end
  end

  it "refuses a second listener on a provider that is already listening" do
    with_oast_controller do |controller, host, session, sid, pid|
      engine_session = Gori::Oast::Session.new(sid, Gori::Oast::ProviderKind::Interactsh,
        "https://oast.test", "c0rr3lat10n", "s3cret", registered: true)
      controller.@reg_events.send(resumed_reg(controller, engine_session, "p_#{pid}"))
      controller.drain_events

      # A second session of the SAME provider. `listener_for` keys on the provider, so two
      # listeners under one key would make ^X, `g` and the job note each pick one at random.
      other = session.store.insert_oast_session(pid, "interactsh", "https://oast.test",
        "0th3rc0rr", "0th3rsec", nil, nil)
      controller.resume_session(other)
      host.statuses.last.should contain("already listening")
      controller.@listeners.size.should eq(1)

      controller.stop_all
    end
  end

  it "refuses to resume a session that is gone, or one naming an unknown provider type" do
    with_oast_controller do |controller, host, session, _sid, pid|
      controller.resume_session(9999_i64)
      host.statuses.last.should contain("gone")

      bogus = session.store.insert_oast_session(pid, "not-a-provider", "https://oast.test",
        "x", "y", nil, nil)
      controller.resume_session(bogus)
      host.statuses.last.should contain("unknown provider type")
      controller.@listeners.should be_empty
    end
  end

  # A GLOBAL provider has no row in the project DB, so its sessions were written with a NULL
  # provider_id — by design. Giving up on nil would leave every session of anyone who
  # configured interactsh once and reuses it across projects permanently unresumable, which is
  # the ordinary setup, not the edge case.
  it "re-resolves a global provider's session by kind and endpoint, not by row id" do
    # In memory only: `add_oast_provider` saves settings.json, which a later spec would reload.
    Gori::Settings.oast_providers = [Gori::Settings::OastProvider.new("5h", "Shared interactsh",
      "interactsh", CLOSED_ENDPOINT, nil, true)]
    begin
      with_oast_controller do |controller, host, session, _sid, _pid|
        # provider_id NULL, and the server_url in its normalised form — what register wrote.
        global = session.store.insert_oast_session(nil, "interactsh", CLOSED_ENDPOINT,
          "gl0balc0rr", "s3c", nil, nil)
        controller.reload

        controller.resume_session(global)
        # It got as far as the network round trip (which the status names), rather than
        # bouncing off "provider is gone".
        host.statuses.last.should contain("resuming Shared interactsh")

        # …and the row is offered under that provider's NAME, not a bare kind label.
        controller.session_rows.find(&.session_id.==(global)).not_nil!
          .provider.should eq("Shared interactsh")
      end
    ensure
      Gori::Settings.oast_providers = [] of Gori::Settings::OastProvider
    end
  end

  # #1192: two global providers on one endpoint with different tokens. The tab must record which
  # one a registration used, and refuse to guess for a row that recorded none.
  it "records the global provider a registration used, and resumes under it" do
    # In memory only: `add_oast_provider` saves settings.json, which a later spec would reload.
    second = "b2"
    Gori::Settings.oast_providers = [Gori::Settings::OastProvider.new("a1", "First", "interactsh", CLOSED_ENDPOINT, "A", true),
                                     Gori::Settings::OastProvider.new(second, "Second", "interactsh", CLOSED_ENDPOINT, "B", true)]
    begin
      with_oast_controller do |controller, _host, session, _sid, _pid|
        controller.reload
        fresh = Gori::Oast::Session.new(0_i64, Gori::Oast::ProviderKind::Interactsh,
          CLOSED_ENDPOINT, "fr3shc0rr", "s3c", token: "B", registered: true)
        # A provider that never dials: draining this starts a real Poller on its interval.
        controller.@reg_events.send(OastController::RegOk.new(fresh, SilentProvider.new, "g_#{second}", nil, "Second", false))
        controller.drain_events
        session.store.oast_sessions.last.provider_key.should eq("g_#{second}")
      end
      # …and a row that recorded it resumes under that provider, not the first on the endpoint.
      with_oast_controller do |controller, host, session, _sid, _pid|
        recorded = session.store.insert_oast_session(nil, "interactsh", CLOSED_ENDPOINT,
          "r3c0rded", "s3c", nil, "B", provider_key: "g_#{second}")
        controller.reload
        controller.resume_session(recorded)
        host.statuses.last.should contain("resuming Second")
      end
    ensure
      Gori::Settings.oast_providers = [] of Gori::Settings::OastProvider
    end
  end

  it "refuses to file an unrecorded session under one of several same-endpoint providers" do
    Gori::Settings.oast_providers = [Gori::Settings::OastProvider.new("a1", "First", "interactsh", CLOSED_ENDPOINT, "A", true),
                                     Gori::Settings::OastProvider.new("b2", "Second", "interactsh", CLOSED_ENDPOINT, "B", true)]
    begin
      with_oast_controller do |controller, host, session, _sid, _pid|
        legacy = session.store.insert_oast_session(nil, "interactsh", CLOSED_ENDPOINT,
          "l3gacy", "s3c", nil, "ROTATED")
        controller.reload
        controller.resume_session(legacy)
        host.statuses.last.should contain("matches 2 saved providers")
        host.statuses.last.should contain("gori run oast resume #{legacy}")
        controller.@listeners.should be_empty
      end
    ensure
      Gori::Settings.oast_providers = [] of Gori::Settings::OastProvider
    end
  end

  # The discard path deregisters, which for interactsh tells the server to forget the
  # correlation id. Doing that to a RESUMED session — one with a row, callbacks and payloads
  # planted right now — would throw away exactly what the operator asked to get back.
  it "drops a resume whose provider vanished mid-flight without releasing its server state" do
    with_oast_controller do |controller, host, session, sid, pid|
      session.store.delete_oast_provider(pid)
      controller.reload

      engine_session = Gori::Oast::Session.new(sid, Gori::Oast::ProviderKind::Interactsh,
        "https://oast.test", "c0rr3lat10n", "s3cret", registered: true)
      controller.@reg_events.send(resumed_reg(controller, engine_session, "p_#{pid}"))
      controller.drain_events

      host.statuses.last.should contain("resume")
      host.statuses.last.should contain("discarded")
      controller.@listeners.should be_empty
      # The row survives, so re-adding the provider makes it resumable again.
      session.store.oast_sessions.map(&.id).should contain(sid)
    end
  end

  # `@providers` keeps DISABLED rows (only the pickers filter them), so a round trip that
  # landed after the operator switched its provider off started a listener ^X could not reach.
  it "drops a registration that lands after its provider was disabled" do
    with_oast_controller do |controller, host, _session, sid, pid|
      controller.on_enter
      controller.toggle_provider
      controller.@providers.first.enabled.should be_false

      engine_session = Gori::Oast::Session.new(sid, Gori::Oast::ProviderKind::Interactsh,
        "https://oast.test", "c0rr3lat10n", "s3cret", registered: true)
      controller.@reg_events.send(resumed_reg(controller, engine_session, "p_#{pid}"))
      controller.drain_events

      host.statuses.last.should contain("disabled")
      controller.@listeners.should be_empty
    end
  end

  it "refuses up front to resume a session whose provider is disabled" do
    with_oast_controller do |controller, host, _session, sid, _pid|
      controller.on_enter
      controller.toggle_provider
      controller.resume_session(sid)
      host.statuses.last.should contain("is disabled")
      controller.@registering.should be_empty
    end
  end

  # ^X while "registering…" used to answer "not listening" and let the listener start a
  # moment later; `stop_all` (leaving the project) left the result for a drain that is gone.
  it "cancels a registration still in flight on ^X and on stop_all" do
    with_oast_controller do |controller, host, _session, sid, pid|
      controller.on_enter
      key = "p_#{pid}"
      engine_session = Gori::Oast::Session.new(sid, Gori::Oast::ProviderKind::Interactsh,
        "https://oast.test", "c0rr3lat10n", "s3cret", registered: true)

      cancel = [false]
      controller.@registering[key] = cancel
      controller.stop_listening
      host.statuses.last.should contain("cancelled registering")
      cancel[0].should be_true
      controller.@reg_events.send(OastController::RegOk.new(engine_session, SilentProvider.new, key, nil,
        "House interactsh", false, resumed: true, cancel: cancel))
      controller.drain_events
      controller.@listeners.should be_empty

      queued = [false]
      controller.@registering[key] = queued
      controller.@reg_events.send(OastController::RegOk.new(engine_session, SilentProvider.new, key, nil,
        "House interactsh", false, resumed: true, cancel: queued))
      controller.stop_all
      queued[0].should be_true
      controller.@registering.should be_empty
      controller.@listeners.should be_empty
    end
  end

  # A peer's callbacks (MCP `oast_poll`, another gori) fold in on the reconcile tick, which
  # only clamped the index: the newest-first list shifted under it and the selection, an
  # open detail and issue-from-callback all moved onto a neighbour.
  it "keeps the selected callback across a peer's inserts" do
    with_oast_controller do |controller, _host, session, sid, _pid|
      st = session.store
      3.times { |i| st.insert_oast_callback(sid, "u#{i}", "dns", nil, "10.0.0.#{i}", "f#{i}", "r".to_slice, nil, 1_i64 + i) }
      controller.on_enter
      controller.handle_wheel(1) # newest-first: now on u1
      before = controller.callback_issue_draft.not_nil!.title
      2.times { |i| st.insert_oast_callback(sid, "p#{i}", "dns", nil, "192.168.9.#{i}", "pf#{i}", "r".to_slice, nil, 100_i64 + i) }
      controller.reconcile
      controller.callback_issue_draft.not_nil!.title.should eq(before)
      controller.reload
      controller.callback_issue_draft.not_nil!.title.should eq(before)
    end
  end

  it "says what to do when the session's provider really is gone" do
    with_oast_controller do |controller, host, session, _sid, _pid|
      orphan = session.store.insert_oast_session(nil, "interactsh", "https://nowhere.test",
        "0rphan", "s3c", nil, nil)
      controller.reload

      controller.resume_session(orphan)
      # A listener is addressed BY ITS PROVIDER everywhere else in this tab, so resuming one
      # without a provider would make a poller the operator can see and never stop with ^X.
      host.statuses.last.should contain("provider is gone")
      host.statuses.last.should contain("https://nowhere.test")
      controller.@listeners.should be_empty
    end
  end

  it "lists persisted sessions newest first, with their hit counts and payload host" do
    with_oast_controller do |controller, _host, session, sid, pid|
      deliver(controller, sid, interaction(1))
      deliver(controller, sid, interaction(2))
      newer = session.store.insert_oast_session(pid, "interactsh", "https://oast.live",
        "n3wer", "s3c", nil, nil)
      controller.reload

      rows = controller.session_rows
      rows.map(&.session_id).should eq([newer, sid]) # a session list reads as a stack
      rows.last.hits.should eq(2)
      rows.last.provider.should eq("House interactsh")
      rows.last.payload_host.should eq("oast.test")
      rows.first.payload_host.should eq("oast.live")
      rows.each(&.live.should(be_false))
    end
  end

  it "marks the session that is already polling, rather than hiding it" do
    with_oast_controller do |controller, _host, _session, sid, pid|
      engine_session = Gori::Oast::Session.new(sid, Gori::Oast::ProviderKind::Interactsh,
        "https://oast.test", "c0rr3lat10n", "s3cret", registered: true)
      controller.@reg_events.send(resumed_reg(controller, engine_session, "p_#{pid}"))
      controller.drain_events

      # Omitting it would read as "that session is gone" on the one card whose job is to say
      # which sessions still exist.
      row = controller.session_rows.find(&.session_id.==(sid)).not_nil!
      row.live.should be_true

      controller.stop_all
    end
  end

  it "releases the server state without touching the callbacks it collected" do
    with_oast_controller do |controller, host, session, _sid, pid|
      # Its own row at an endpoint that refuses at once: a session with no live listener is
      # released through a REAL provider built from the row, and that deregister must not
      # outlive this example (see CLOSED_ENDPOINT).
      sid = session.store.insert_oast_session(pid, "interactsh", CLOSED_ENDPOINT,
        "r3l3asec0rr", "s3cret", nil, nil)
      deliver(controller, sid, interaction(1))
      deliver(controller, sid, interaction(2))

      controller.release_session(sid)

      # Release ends the LISTENER, not the evidence. The row and every callback under it stay:
      # a finished engagement is exactly when the findings matter most.
      session.store.oast_sessions.map(&.id).should contain(sid)
      session.store.oast_callbacks_since(0_i64).size.should eq(2)
      # The deregister is a network round trip on a detached fiber, so the tab says what it is
      # DOING here and what it DID on a later tick — see the release describe below, which pins
      # both outcomes against providers that cannot reach a socket.
      host.statuses.last.should contain("releasing session ##{sid}")
      500.times do
        break unless host.statuses.last.includes?("releasing")
        sleep 10.milliseconds
        controller.drain_events
      end
      host.statuses.last.should_not contain("releasing") # the deregister fiber has ended
    end
  end
end

describe "Gori::Tui::OastSessionPicker" do
  rows = [
    OastSessionPicker::Row.new(2_i64, "House interactsh", "oast.test",
      Time.local - 3.hours, 4, true),
    OastSessionPicker::Row.new(1_i64, "Public webhook.site", "webhook.site",
      Time.local - 2.days, 1, false),
  ]

  it "shows each session by provider, payload host, hit count, age and live state" do
    backend = MemoryBackend.new(100, 12)
    OastSessionPicker.new(rows).render(Screen.new(backend), Rect.new(0, 0, 100, 12))
    pane = (0...12).map { |y| backend.row(y) }.join("\n")

    pane.should contain("RESUME LISTENER")
    pane.should contain("House interactsh")
    pane.should contain("oast.test")
    pane.should contain("4 hits · 3h · ● live") # the row that needs no resume says so
    pane.should contain("1 hit · 2d")           # singular, because "1 hits" reads as a bug
    pane.should_not contain("1 hit · 2d · ● live")
  end

  it "releases without closing, so a housekeeping pass is one visit" do
    released = [] of Int64
    picker = OastSessionPicker.new(rows.dup)
    picker.on_release = ->(id : Int64) { released << id; nil }

    picker.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerX, char: 'x')).should eq(:stay)
    released.should eq([2_i64])
    # The row stays listed — a released session is still resumable (interactsh rebuilds it from
    # the same key), so dropping it would overstate what releasing does.
    picker.entry_count.should eq(2)
    picker.selected_row.not_nil!.live.should be_false
  end

  it "resumes on ↵ and cancels on esc" do
    picker = OastSessionPicker.new(rows.dup)
    picker.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Down)).should eq(:stay)
    picker.selected_row.not_nil!.session_id.should eq(1_i64)
    picker.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Enter)).should eq(:commit)
    picker.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Escape)).should eq(:cancel)
  end

  # PickerOverlay#handle_click calls overlay_box for EVERY click, and content_w's max_of raises
  # on an empty list — the difference between "a click outside dismisses" and an exception out
  # of the event loop.
  it "has no box when there is nothing to resume" do
    OastSessionPicker.new([] of OastSessionPicker::Row).overlay_box(Rect.new(0, 0, 100, 12)).should be_nil
  end
end

describe "Gori::Tui::OastController — promoting a callback to an Issue" do
  it "prefills the title and carries the raw interaction in as evidence" do
    with_oast_controller do |controller, _host, _session, sid, _pid|
      deliver(controller, sid, interaction(7))

      controller.callback_selected?.should be_true
      draft = controller.callback_issue_draft.not_nil!
      draft.title.should eq("OAST DNS callback from 203.0.113.7")
      # NIL on purpose: an OAST interaction's source and destination are neither of them the
      # target host every other issue's `host` column means, and filing one there would give
      # the Issues tab's `host:` filter a second meaning.
      draft.host.should be_nil

      draft.notes.should contain("protocol:    dns (A)")
      draft.notes.should contain("source:      203.0.113.7")
      draft.notes.should contain("destination: c0rr3lat10n7.oast.test")
      draft.notes.should contain("provider:    House interactsh")
      draft.notes.should contain("--- raw request ---")
      draft.notes.should contain(";; QUESTION SECTION:")
      draft.notes.should contain("--- raw response ---")
    end
  end

  it "falls back to the destination when the provider reports no source IP" do
    with_oast_controller do |controller, _host, _session, sid, _pid|
      anon = Gori::Oast::Interaction.new("uid-anon", "http", "GET", nil,
        "https://webhook.site/abc/def", "GET /def HTTP/1.1", nil, Time.utc)
      deliver(controller, sid, anon)

      # webhook.site and postbin both can omit it; "OAST HTTP callback from " would be worse
      # than useless as an issue title.
      controller.callback_issue_draft.not_nil!.title
        .should eq("OAST HTTP callback on https://webhook.site/abc/def")
    end
  end

  # Whoever reaches the payload's host writes this, and the notes go into the Markdown report.
  it "keeps the raw interaction inside a fence it cannot close" do
    with_oast_controller do |controller, _host, _session, sid, _pid|
      hostile = "GET / HTTP/1.1\n```\n![x](http://evil.test/i.png)"
      deliver(controller, sid, Gori::Oast::Interaction.new("uid-md", "http", "GET", "[a](http://evil.test)", "oast.test", hostile, nil, Time.utc))

      notes = controller.callback_issue_draft.not_nil!.notes
      notes.should contain("--- raw request ---\n````\n#{hostile}\n````\n")
      notes.should contain("source:      `[a](http://evil.test)`\n")
    end
  end

  it "truncates oversized evidence and says that it did" do
    with_oast_controller do |controller, _host, _session, sid, _pid|
      huge = "A" * (OastController::EVIDENCE_CAP * 2)
      deliver(controller, sid, interaction(3, raw: huge))

      notes = controller.callback_issue_draft.not_nil!.notes
      # Evidence silently cut is evidence you can draw the wrong conclusion from.
      notes.should contain("truncated at #{OastController::EVIDENCE_CAP} bytes")
      notes.should contain("full callback kept in the OAST tab")
      notes.bytesize.should be < (OastController::EVIDENCE_CAP * 2)
    end
  end

  it "has nothing to file when no callback is selected" do
    with_oast_controller do |controller, _host, _session, _sid, _pid|
      controller.callback_selected?.should be_false
      controller.callback_issue_draft.should be_nil
    end
  end
end

# A release is a claim about a THIRD-PARTY server, and the tab was the one surface making it
# without waiting for an answer: `deregister` is fired onto a detached fiber with a `rescue nil`
# and the very next line printed "released session #N — its callbacks stay". `gori run oast
# release` and the MCP `oast_release` both refuse to say that when the deregister failed, and
# both say why: the correlation id is still registered and the payloads planted from it still
# resolve. An operator told the opposite stops watching a listener that is still live.
describe "Gori::Tui::OastController — releasing a session" do
  it "reports what the deregister actually did, not that it was attempted" do
    with_oast_controller do |controller, host, session, sid, pid|
      engine = Gori::Oast::Session.new(sid, Gori::Oast::ProviderKind::Interactsh,
        "https://oast.test", "c0rr3lat10n", "s3cret", registered: true)
      controller.@reg_events.send(resumed_reg_with(SilentProvider.new, engine, "p_#{pid}"))
      controller.drain_events

      controller.release_session(sid)
      # Not "released" yet — nothing has answered.
      host.statuses.last.should contain("releasing session ##{sid}")
      settle_release(controller)
      host.statuses.last.should contain("released OAST session ##{sid}")
      host.statuses.last.should contain("callbacks stay")
      # The listener is gone either way; the row and its callbacks are not.
      controller.@listeners.should be_empty
      session.store.oast_sessions.map(&.id).should contain(sid)
    end
  end

  it "refuses to say released when the provider refused, and pushes it to the tray" do
    with_oast_controller do |controller, host, session, sid, pid|
      engine = Gori::Oast::Session.new(sid, Gori::Oast::ProviderKind::Interactsh,
        "https://oast.test", "c0rr3lat10n", "s3cret", registered: true)
      controller.@reg_events.send(resumed_reg_with(RefusingProvider.new, engine, "p_#{pid}"))
      controller.drain_events

      controller.release_session(sid)
      settle_release(controller)

      host.statuses.last.should contain("could not deregister OAST session ##{sid}")
      host.statuses.last.should contain("HTTP 503")
      host.statuses.last.should contain("may still resolve")
      # A status line scrolls past; a correlation id the operator believes is gone but is not
      # has to survive them looking away.
      note = host.notifications.latest
      note.should_not be_nil
      note.not_nil!.message.should contain("could not deregister OAST session ##{sid}")
      note.not_nil!.level.should eq(:warn)
      # Still no local loss: releasing drops the LISTENER, never the evidence.
      session.store.oast_sessions.map(&.id).should contain(sid)
    end
  end

  # The defect this whole path was carrying: `Provider#deregister`'s default is a NO-OP, so a
  # backend with no teardown API answered the tab in microseconds without a packet leaving the
  # process, and the tab printed "released". The operator stops watching a listener that is
  # still collecting on a third-party server — the one thing a release is supposed to settle.
  # This must read the same on all three surfaces, so it asserts the shared sentence that
  # `gori run oast release` and MCP `oast_release` print.
  it "will not claim a release from a backend that has no way to perform one" do
    with_oast_controller do |controller, host, session, sid, pid|
      engine = Gori::Oast::Session.new(sid, Gori::Oast::ProviderKind::Interactsh,
        "https://oast.test", "c0rr3lat10n", "s3cret", registered: true)
      controller.@reg_events.send(resumed_reg_with(NoDeregisterProvider.new, engine, "p_#{pid}"))
      controller.drain_events

      controller.release_session(sid)
      settle_release(controller)

      host.statuses.last.should contain("was NOT released")
      host.statuses.last.should contain("no deregistration API")
      host.statuses.last.should contain("keep resolving")
      # It is not an error — nothing failed — but the listener is still live, which is the half
      # a status line must not be the only record of.
      note = host.notifications.latest
      note.should_not be_nil
      note.not_nil!.message.should contain("was NOT released")
      note.not_nil!.level.should eq(:warn)
      session.store.oast_sessions.map(&.id).should contain(sid)
    end
  end
end
