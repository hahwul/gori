require "../support/settings"
require "../support/verb_registry"
require "../../src/gori/tui/settings_view"

include Gori::Tui

# The full set of symbols Runner#open_settings knows how to dispatch (form sections, the four
# dedicated overlays, and :reset_all, which raises the factory-reset confirm rather than
# opening anything). If a catalog entry named a symbol outside this set, both the palette verb
# and the tab opener would hit Runner's internal "unknown settings section" guard.
KNOWN_SETTINGS_SECTIONS = [
  :network, :editor, :mouse, :keys, :theme, :statusline, :display, :companion, :notifications,
  :general, :tabs, :hosts, :env, :prefix, :user_agents, :hotkeys, :reset_all, :mcp, :mcp_permissions,
  :mcp_features,
]

# SettingsCatalog is the single source of truth both the Ctrl-P palette and the Settings
# tab read. These tests guard the invariants that keep the two surfaces from drifting:
# every catalog entry must be a real palette verb AND a real open_settings target, and
# every inline (:form) section must have fields the shared engine knows how to render.
describe Gori::Tui::SettingsCatalog do
  it "registers exactly one palette verb per catalog section (ids match)" do
    registry = Gori::Verbs.registry
    SettingsCatalog::SECTIONS.each do |s|
      registry[s.id]?.should_not be_nil # the loop in verbs/core.cr must have registered it
      registry[s.id].category.should eq(Gori::Verb::Category::Settings)
    end
    # …and the only Settings-category verbs are the catalog sections + the generic
    # "settings.open" (opens the modal at its group picker), nothing stray.
    settings_ids = registry.select(&.category.settings?).map(&.id).sort
    (settings_ids - ["settings.open"]).should eq(SettingsCatalog::SECTIONS.map(&.id).sort)
  end

  it "only names sections open_settings can actually dispatch" do
    SettingsCatalog::SECTIONS.each { |s| KNOWN_SETTINGS_SECTIONS.should contain(s.sym) }
  end

  it "gives every inline (:form) section fields the shared engine can render" do
    SettingsCatalog::SECTIONS.select(&.kind.==(:form)).each do |s|
      SettingsView::SECTIONS[s.sym]?.should_not be_nil # render_fields_into reads this
      SettingsView::SECTIONS[s.sym].empty?.should be_false
    end
  end

  it "groups tab layout, keyboard behavior and global variables by purpose" do
    SettingsCatalog::GROUPS.map(&.first).should eq([:general, :appearance, :editor, :variables, :network, :ai])
    SettingsCatalog.sections_in(:appearance).map(&.sym).should eq([:theme, :display, :tabs, :companion])
    SettingsCatalog.sections_in(:editor).map(&.title).should eq(["Editor", "Key Behavior", "Key Bindings", "Mouse"])
    SettingsCatalog.sections_in(:variables).map(&.sym).should eq([:env, :prefix, :user_agents])
    SettingsCatalog.sections_in(:network).map(&.sym).should eq([:network])
  end

  it "assigns every tab-visible section to a declared group" do
    group_syms = SettingsCatalog::GROUPS.map(&.first)
    SettingsCatalog::SECTIONS.select(&.in_tab).each { |s| group_syms.should contain(s.group) }
  end

  it "yields a non-empty, in_tab-only member list for each group (drives the sub-tabs)" do
    SettingsCatalog::GROUPS.each do |(sym, _label)|
      members = SettingsCatalog.sections_in(sym)
      members.empty?.should be_false
      members.all?(&.in_tab).should be_true
    end
  end

  # ^R in the Preferences modal advertises itself on every row. `resettable` is what makes
  # that honest for the OPENER rows, which have no working copy there: false means "there is
  # nothing to restore here", and the view says so instead of falling through to silence. The
  # false ones hold operator DATA (typed env values, a hand-built hostname map, a User-Agent list) rather
  # than preferences — only the full factory reset clears those, and it warns first.
  it "protects operator data and the shared prefix from row resets" do
    SettingsCatalog::SECTIONS.reject(&.resettable).map(&.sym).sort_by(&.to_s).should eq([:env, :hosts, :prefix, :user_agents])
  end

  it "keeps the Host overrides section out of the tab (reachable via Network's opener field)" do
    hosts = SettingsCatalog::SECTIONS.find(&.sym.==(:hosts)).not_nil!
    hosts.in_tab.should be_false
    SettingsCatalog.sections_in(hosts.group).map(&.sym).should_not contain(:hosts)
  end
end
