require "./hint_row"
require "./history_view"

module Gori::Tui
  # History list, preview and detail have different navigation and exit keys.
  module HistoryHints
    def self.build(view : HistoryView, registry : Verb::Registry, menu : HintRow::Menu?, *, detail : Bool,
                   ascii : Bool = ConsoleGlyphs.ascii?) : HintRow
      return HintRow.filter(view, ascii) if !detail && view.querying?
      row = HintRow.new(registry, ascii, menu: menu)
      if detail
        detail_hints(row, view)
      else
        list_hints(row, view, registry)
      end
      row
    end

    private def self.list_hints(row : HintRow, view : HistoryView, registry : Verb::Registry) : Nil
      if view.awaiting_first_flow?
        if key = Hotkeys.binding_for(registry, "browser.open")
          row.chord(key, "Open browser")
        else
          row.verb("history.proxied-browser", "Open browser")
        end
      else
        navigation_hints(row, view) if view.selected_id
        row.verb("history.toggle-follow", "Toggle follow", :context) unless view.follow?
        row.verb("history.query", "Filter")
        if view.selected_id || view.mark_count > 0
          row.verb("history.repeater", "Repeater", :extra)
          row.verb("issue.create", "Issue", :extra)
        end
        row.verb("history.clear", view.mark_count > 0 ? "Clear all" : "Clear") unless view.project_empty?
        row.verb("intercept.toggle", "Intercept", :extra)
      end
      row.add("Space", "Menu", :essential)
      row.add("Esc", view.mark_count > 0 ? "Unmark" : "Tabs", :exit)
    end

    private def self.navigation_hints(row : HintRow, view : HistoryView) : Nil
      if view.preview_enabled? && view.preview_focus != :list
        request = view.preview_focus == :req
        row.arrows("Scroll", :primary)
        row.add("Tab", request ? "Response" : "Tabs", compact: "↹")
        row.add("Shift+Tab", request ? "List" : "Request", :secondary, compact: "⇧↹")
      else
        row.arrows("Move")
        row.add("Tab", "Preview", compact: "↹") if view.preview_enabled?
      end
      row.add("Enter", "Open", compact: "↵")
    end

    private def self.detail_hints(row : HintRow, view : HistoryView) : Nil
      strip = view.detail_strip_focus?
      if strip
        row.arrows("Panes", :primary, horizontal: true)
        row.add("Enter", "Read", compact: "↵")
      elsif view.detail_navigable?
        row.arrows("Move")
        # The detail uses Runner's fixed Find guard even under the Vim keyset.
        row.command("f", "Find", :essential)
      else
        row.arrows("Scroll", :primary)
      end
      if view.detail_pane.in?(:request, :response)
        row.verb("detail.toggle-hex", "Hex", :secondary)
        row.verb("detail.toggle-pretty", "Pretty", :secondary) unless view.hex_view?
      end
      if !strip && view.detail_unicode_offer?
        row.verb("detail.toggle-unicode", view.unicode_decoded? ? "Wire" : "Decode", :secondary)
      end
      row.verb("detail.repeater", "Repeater", :extra)
      if view.step_available?
        row.verb("detail.next-item", "Next", :extra)
        row.verb("detail.prev-item", "Previous", :extra)
      end
      row.add("Space", "Menu", :essential)
      row.add("Esc", strip ? "Back" : "Strip", :exit)
    end
  end
end
