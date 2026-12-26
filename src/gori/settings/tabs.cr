require "json"

# TAB BAR section: top tab-bar order/visibility. See settings.cr for the
# module-level overview and the load/save/serialize orchestration.
module Gori::Settings
  # Top tab-bar layout: ordered {tab-id, visible?}. Empty = never customized → Chrome
  # reconciles to catalog defaults. Opaque String ids (Crystal has no runtime String→Symbol);
  # Chrome maps ids→catalog symbols. Only an EXPLICIT false hides a tab.
  class_property tab_prefs : Array({String, Bool}) = [] of {String, Bool}

  # Independent of slot order and visibility. An untouched profile follows the
  # catalog defaults even if a single tool has opted into vertical sub-tabs.
  class_property subtab_sidebars = Set(String).new

  private def self.parse_subtab_sidebars(node : JSON::Any?) : Nil
    self.subtab_sidebars = sidebar_ids(node) if node.try(&.as_a?)
  end

  private def self.sidebar_ids(node : JSON::Any?) : Set(String)
    node.try(&.as_a?).try(&.compact_map(&.as_s?).reject(&.blank?).to_set) || Set(String).new
  end

  # Each tool is an independent preference. Apply just this window's changes
  # to the latest snapshot, including when the last removal omitted the key.
  private def self.merge_subtab_sidebars(mine : JSON::Any?, base : JSON::Any?, disk : JSON::Any?) : JSON::Any?
    local = sidebar_ids(mine)
    original = sidebar_ids(base)
    merged = (sidebar_ids(disk) - (original - local)) | (local - original)
    JSON::Any.new(merged.to_a.sort.map { |id| JSON::Any.new(id) }) unless merged.empty?
  end

  # Tolerant tab-bar parse: a non-array (or absent) node keeps the current value;
  # entries missing/blank "id" are dropped; "visible" absent or non-bool ⇒ visible
  # (never hide a tab from a malformed flag). Unknown/duplicate ids are left for
  # Chrome.reconcile to normalize against the canonical catalog.
  private def self.parse_tab_prefs(node : JSON::Any?) : Array({String, Bool})
    arr = node.try(&.as_a?)
    return tab_prefs unless arr
    out = [] of {String, Bool}
    arr.each do |e|
      next unless o = e.as_h?
      id = o["id"]?.try(&.as_s?)
      next if id.nil? || id.empty?
      out << {id, o["visible"]?.try(&.as_bool?) != false} # only explicit false hides
    end
    out
  end

  # Factory reset for this section (dispatched by Settings.reset_to_factory). Empty is the
  # "never customized" state Chrome.reconcile reads as "use the catalog order with only
  # DEFAULT_HIDDEN hidden" — the same thing the TAB BAR editor's own `r` restores.
  private def self.reset_tabs : Nil
    self.subtab_sidebars = Set(String).new
    self.tab_prefs = [] of {String, Bool}
  end

  # Omit when empty so an untouched install never writes an ambiguous "tabs": []
  # (a human reader might misread it as "all hidden").
  private def self.serialize_tabs(j : JSON::Builder) : Nil
    j.field "subtab_sidebars", subtab_sidebars.to_a.sort unless subtab_sidebars.empty?
    unless tab_prefs.empty?
      j.field "tabs" do
        j.array do
          tab_prefs.each { |(id, vis)| j.object { j.field "id", id; j.field "visible", vis } }
        end
      end
    end
  end
end
