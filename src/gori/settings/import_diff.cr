module Gori::Settings
  # Compare the canonical form on both sides of the actual importer. This accounts for
  # omitted fields, empty tables, validation and normalization without a second parser.
  # Only run this in a standalone settings command, before any workers start.
  def self.import_diff(root : JSON::Any, only : Array(String)? = nil,
                       builtin_themes : Array(String) = [] of String) : ImportDiff
    before = JSON.parse(serialize).as_h
    selected, after, warning = preview_import(root, only)
    changes = selected.to_h do |section|
      {section, ImportDiff.compare(section, before[section]?, after[section]?, builtin_themes)}
    end
    ImportDiff.new(changes, warning)
  end

  # Section readers assign fresh lists, maps and compiled caches. Restore those exact
  # references, even on failure. Reloading JSON cannot restore an omitted section.
  private def self.preview_import(root, only)
    {% begin %}
      {% for field in @type.class_vars %}
        saved_{{ field.id }} = {{ "@@#{field}".id }}
      {% end %}
      begin
        # Some parse warnings include rejected profile values.
        self.warning_io = nil
        @@load_warning = nil
        selected = apply_import(root.as_h, only)
        {selected, JSON.parse(serialize).as_h, !@@load_warning.nil?}
      ensure
        {% for field in @type.class_vars %}
          {{ "@@#{field}".id }} = saved_{{ field.id }}
        {% end %}
      end
    {% end %}
  end

  record ImportDiff, changes : Hash(String, Array(String)), warning : Bool do
    # These sections have fixed field names in the serialized document. Dynamic maps
    # (including bindings and permission names) and list contents stay opaque.
    OBJECTS = %w[network env redaction rewriter saved_views colormarker decoder fuzzer]
    NUMBERS = %w[network.bind_port network.connect_timeout_secs network.io_timeout_secs
      network.capture_max_mib layout.sitemap_expand_depth notifications.retention statusline.interval
      statusline.timeout display.preview_body_kib retention.max_flows hooks.timeout_secs]
    ENUMS = %w[mouse_drag display.detail_pane display.history_time_format display.terminal_title
      layout.history_list_order companion.placement
      companion.motion companion.replies]

    def self.compare(section, before, after, themes) : Array(String)
      return [] of String if before == after
      defaults = PREFERENCE_DEFAULTS[section]?
      if OBJECTS.includes?(section) || (defaults && !defaults.empty?)
        left = before.try(&.as_h?) || defaults || {} of String => JSON::Any
        right = after.try(&.as_h?) || defaults || {} of String => JSON::Any
        return (left.keys | right.keys).compact_map do |key|
          a, b = left[key]?, right[key]?
          next if a == b
          change("#{section}.#{key}", a, b, themes)
        end
      end
      [change(section, before, after, themes)]
    end

    private def self.change(path, before, after, themes) : String
      left, right = before.try(&.as_a?), after.try(&.as_a?)
      if left || right
        return "#{path}  replace list (#{left.try(&.size) || 0} → #{right.try(&.size) || 0})"
      end
      a = visible(path, before, themes)
      b = visible(path, after, themes)
      return "#{path}  #{a} → #{b}" if a && b
      "#{path}  changed (values hidden)"
    end

    private def self.visible(path, value, themes) : String?
      # serialize_redaction omits the disabled flag, even when other fields are present.
      return "false" if path == "redaction.default" && value.nil?
      return unless value
      return value.to_s unless value.as_bool?.nil?
      return value.to_s if value.as_i64? && NUMBERS.includes?(path)
      return value.as_s? if ENUMS.includes?(path)
      return value.as_s? if path == "display.picker_wallpaper" && Settings::PICKER_WALLPAPERS.includes?(value.as_s?)
      return value.as_s? if path == "theme" && themes.includes?(value.as_s?)
      nil
    end
  end
end
