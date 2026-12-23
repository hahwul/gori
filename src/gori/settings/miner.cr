require "json"

# MINER section: last Mine-parameters overlay choices (global scratch, not project
# data). See settings.cr for the module-level overview and the load/save/serialize
# orchestration.
module Gori::Settings
  # Factory values, named rather than inlined so `reset_mine` restores the same numbers
  # the properties below start at instead of a second copy that can drift.
  DEFAULT_MINE_CONCURRENCY = 10
  DEFAULT_MINE_NOTIFY      = "when-found"
  DEFAULT_MINE_KEEP_ALIVE  = true

  # Last Mine-parameters overlay choices (global scratch — not project data).
  # locations: checked location labels; locations_off: the ones the operator UNCHECKED. A label
  # in neither was never offered (a GET has no JSON body), so the popup keeps its own default
  # for it. concurrency/notify mirror the overlay.
  class_property mine_locations : Array(String) = [] of String
  class_property mine_locations_off : Array(String) = [] of String
  class_property mine_concurrency : Int32 = DEFAULT_MINE_CONCURRENCY
  class_property mine_notify : String = DEFAULT_MINE_NOTIFY
  # Reuse one connection across the mine's probes. Mirrors `Settings.discover_keep_alive?`,
  # including the `!= false` read below: a settings file written before this key existed must
  # come back as the default ON, not as an opt-out the operator never chose.
  class_property? mine_keep_alive : Bool = DEFAULT_MINE_KEEP_ALIVE
  class_property? mine_prefs_saved : Bool = false

  # What the Mine popup offers for every request (`Miner::Detect.detect`).
  private MINE_ALWAYS_OFFERED = %w[query headers cookies]

  private def self.parse_mine_prefs(node : JSON::Any?) : Nil
    # ABSENT (nil) leaves the live prefs alone — import_document filters to selected
    # sections then reuses apply_sections, so a profile without `mine` used to clear
    # mine_prefs_saved and the next save erased the operator's Mine overlay choices.
    # Present-but-not-an-object still clears (malformed section, not "untouched").
    return if node.nil?
    obj = node.as_h?
    unless obj
      self.mine_prefs_saved = false
      return
    end
    self.mine_prefs_saved = true
    if locs = obj["locations"]?.try(&.as_a?)
      self.mine_locations = locs.compact_map(&.as_s?).map(&.downcase.strip).reject(&.empty?)
    end
    self.mine_locations_off =
      if off = obj["locations_off"]?.try(&.as_a?)
        off.compact_map(&.as_s?).map(&.downcase.strip).reject(&.empty?)
      elsif locs
        # Written before this key: a location every popup offers was unchecked if it is missing.
        MINE_ALWAYS_OFFERED - mine_locations
      else
        [] of String
      end
    int_field(obj, "concurrency").try { |n| self.mine_concurrency = n }
    obj["notify"]?.try(&.as_s?).try { |s| self.mine_notify = s }
    self.mine_keep_alive = obj["keep_alive"]?.try(&.as_bool?) != false
  end

  # Persist the overlay's last confirmed choices (called when mining starts). `off` is what the
  # popup offered and the operator left unchecked. A location this popup did not offer keeps
  # the answer an earlier one gave.
  def self.save_mine_prefs(locations : Array(String), concurrency : Int32, notify : String,
                           keep_alive : Bool = true, off : Array(String) = [] of String) : Bool
    on = locations.map(&.downcase.strip).reject(&.empty?)
    off = off.map(&.downcase.strip).reject(&.empty?)
    self.mine_locations = on | (mine_locations - off)
    self.mine_locations_off = off | (mine_locations_off - on)
    self.mine_concurrency = concurrency
    self.mine_notify = notify
    self.mine_keep_alive = keep_alive
    self.mine_prefs_saved = true
    save
  end

  # Factory reset for this section (dispatched by Settings.reset_to_factory). Same shape as
  # reset_discover: clearing `mine_prefs_saved` drops the key, the values are what the Mine
  # overlay opens on for the rest of this process.
  private def self.reset_mine : Nil
    self.mine_locations = [] of String
    self.mine_locations_off = [] of String
    self.mine_concurrency = DEFAULT_MINE_CONCURRENCY
    self.mine_notify = DEFAULT_MINE_NOTIFY
    self.mine_keep_alive = DEFAULT_MINE_KEEP_ALIVE
    self.mine_prefs_saved = false
  end

  private def self.serialize_mine(j : JSON::Builder) : Nil
    if mine_prefs_saved?
      j.field "mine" do
        j.object do
          j.field "locations", mine_locations
          j.field "locations_off", mine_locations_off
          j.field "concurrency", mine_concurrency
          j.field "notify", mine_notify
          j.field "keep_alive", mine_keep_alive?
        end
      end
    end
  end
end
