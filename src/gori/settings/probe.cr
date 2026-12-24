require "json"

# PROBE section: how many hosts are probed at once, and the last "Run active scan"
# notification choice (global scratch — the run popup's cycler default). See settings.cr
# for the module-level overview and the load/save/serialize orchestration.
module Gori::Settings
  # Last "Run active scan" notification choice (global scratch — the run popup's cycler
  # default). Mirrors mine_notify's token set ("when-found"/"off"/"always").
  DEFAULT_PROBE_ACTIVE_NOTIFY = "when-found"

  class_property probe_active_notify : String = DEFAULT_PROBE_ACTIVE_NOTIFY

  # Hosts an active scan probes at the same time, the live one and a headless one alike. Each
  # host still gets one request at a time (`Probe::Active::HostQueue`), so this is about the
  # total: the ceiling is low because hosts behind one CDN or WAF add up there.
  DEFAULT_PROBE_CONCURRENCY =  4
  PROBE_CONCURRENCY_MAX     = 16

  class_getter probe_concurrency : Int32 = DEFAULT_PROBE_CONCURRENCY

  def self.probe_concurrency=(hosts : Int32) : Int32
    @@probe_concurrency = hosts.clamp(1, PROBE_CONCURRENCY_MAX)
  end

  # Persist the "Run active scan" popup's last notification choice.
  def self.save_probe_active_notify(notify : String) : Bool
    self.probe_active_notify = notify
    save
  end

  # Factory reset for this section (dispatched by Settings.reset_to_factory).
  private def self.reset_probe : Nil
    self.probe_active_notify = DEFAULT_PROBE_ACTIVE_NOTIFY
    self.probe_concurrency = DEFAULT_PROBE_CONCURRENCY
  end

  private def self.parse_probe(obj : Hash(String, JSON::Any)) : Nil
    obj["active_notify"]?.try(&.as_s?).try { |s| self.probe_active_notify = s }
    int_field(obj, "concurrency").try { |n| self.probe_concurrency = n }
  end

  private def self.serialize_probe(j : JSON::Builder) : Nil
    j.field "probe" do
      j.object do
        j.field "active_notify", probe_active_notify
        j.field "concurrency", probe_concurrency
      end
    end
  end
end
