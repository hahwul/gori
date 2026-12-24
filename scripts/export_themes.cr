# Refresh the playground after changing a built-in palette:
# crystal run scripts/export_themes.cr
require "../src/gori/tui/theme"

private def palette_hex(palette : Gori::Tui::Theme::Palette)
  fields = {} of String => String
  {% for field in Gori::Tui::Theme::Palette.instance_vars %}
    fields[{{ field.name.stringify }}] = "#%02x%02x%02x" % palette.{{ field.name }}.to_rgb_components
  {% end %}
  fields
end

themes = Gori::Tui::Theme::BUILTIN_THEMES.transform_values { |palette| palette_hex(palette) }
File.write(File.join(__DIR__, "../docs/static/data/themes.json"), themes.to_pretty_json + "\n")
